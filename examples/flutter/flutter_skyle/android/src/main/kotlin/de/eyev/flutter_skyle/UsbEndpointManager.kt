package de.eyev.flutter_skyle

import android.annotation.TargetApi
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.*
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.nio.ByteBuffer
import java.util.concurrent.TimeoutException


class UsbEndpointManager(
    private val context: Context,
    private val onDeviceConnected: (UsbDevice) -> Unit,
    private val onDeviceDisconnected: (UsbDevice) -> Unit,
    private val onOpenedSession: () -> Unit,
    // Fired when the Skyle Link usb_capable state changes: true when the
    // platform USB permission is granted, false ONLY on an explicit denial.
    // A detach is not a capability change - the permission is sticky across
    // unplugs (the manifest route re-grants it on attach) and the supervisor
    // answers a revocation while OWNER with a live hub handover (BYE to every
    // Skyle Link client, port freed), which must not happen on every unplug.
    // The host re-pushes the identity so the supervisor re-evaluates its
    // election eligibility. Called on the main looper.
    private val onUsbCapableChanged: (Boolean) -> Unit = {}
) : UsbTransportCallback {
    private val usbManager = context.getSystemService(Context.USB_SERVICE) as UsbManager
    private val connectionLock = Any()

    // Per-direction transfer locks. IN and OUT are independent USB pipes, so a
    // write blocked on its timeout must never delay reads: when reads stall, the
    // device's writer queue backs up and the device declares the client inactive
    // (heartbeat timeout -> soft reset). closeDevice() acquires BOTH transfer
    // locks before closing the native connection, so an in-flight bulkTransfer
    // can never dereference a freed libusbhost context (SIGSEGV).
    // Lock order when nesting: readLock -> writeLock -> connectionLock.
    private val readLock = Any()
    private val writeLock = Any()

    private var connectedDevice: UsbDevice? = null
    private var connection: UsbDeviceConnection? = null
    private var endpointIn: UsbEndpoint? = null
    private var endpointOut: UsbEndpoint? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    // Bulk IN read kept pending across read() calls (API 26+, guarded by readLock):
    // the timeout only bounds the wait and never cancels a transfer. bulkTransfer()
    // cancels a transfer that has started but not finished within its timeout (a
    // 4 KB link packet spans several USB packets) and discards the bytes already
    // received, so the packet is lost and the rest arrives without a start marker.
    private var readRequest: UsbRequest? = null
    private var readRequestQueued = false
    private var readByteBuffer: ByteBuffer? = null
    private var readDataReady = false  // readByteBuffer holds completed bytes not yet handed out

    private val targetVendorId = 0x3729
    private val targetProductId = 0x7333

    companion object {
        // A healthy device drains the OUT endpoint in single-digit milliseconds.
        // Keep this short so a stalled device fails writes fast: the C send
        // thread counts consecutive write failures and forces a reconnect,
        // instead of blocked writes stalling the link for 100ms apiece.
        private const val WRITE_TIMEOUT_MS = 20

        // Bounded reap of a cancelled read URB (see dropReadRequest): libusbhost's kernel
        // still owns the aborted transfer until requestWait() returns it, so the UsbRequest
        // must not be closed before then. A USB abort/completion turns around in well under
        // this; if it is exceeded (device wedged) we fall through and accept the stale URB.
        private const val READ_REAP_TIMEOUT_MS = 200L

        // Manifest-grant poll: 100ms steps. 5s covers slow boots where the
        // UsbAttachActivity route needs longer before falling back to an
        // explicit permission dialog.
        private const val GRANT_POLL_INTERVAL_MS = 100L
        private const val GRANT_POLL_MAX_ATTEMPTS = 50

        // Permission watch after the explicit request: polled for as long as the
        // device stays attached, because the grant can still arrive on a path
        // whose broadcast we never get (see watchPermissionAndOpen).
        private const val PERMISSION_WATCH_INTERVAL_MS = 1000L

        // Open retries: a failed openDevice/claimInterface right after attach
        // is usually transient (enumeration still settling, stale connection
        // to a re-enumerated instance not torn down yet). The open path is the
        // ONLY way the link comes up - the native transport callbacks are
        // read/write/isDeviceConnected only, so the C reconnect loop cannot
        // re-trigger it. The retries therefore run for as long as the device
        // stays attached and ownership is wanted: a bounded chain that gave up
        // left the tracker closed until a replug or an app restart.
        private const val OPEN_RETRY_BASE_DELAY_MS = 500L
        private const val OPEN_RETRY_MAX_DELAY_MS = 5000L
    }

    private val isConnected: Boolean
        get() = synchronized(connectionLock) {
            connection != null && connectedDevice != null && endpointIn != null && endpointOut != null
        }

    private var requestingPermission: Boolean = false

    // Cancels pending open retries: bumped when a detach invalidates the chain
    // and when a new chain starts. Retry closures capture the generation at
    // schedule time and bail when it moved on.
    private var openRetryGeneration = 0

    // The permission watch (watchPermissionAndOpen): one chain at a time, a new
    // chain cancels the running one. Main looper only.
    private var permissionWatchGeneration = 0
    private var permissionWatchActive = false

    // Skyle Link supervisor USB ownership gate: the device is opened/claimed
    // ONLY while the C supervisor has granted ownership. The permission flows
    // (manifest grant poll, explicit dialog) keep running regardless - the
    // permission is the supervisor's election eligibility (usb_capable), the
    // open is the granted ownership. Confined to the main looper: every open/
    // close path already runs there, and setOwnershipWanted posts.
    private var ownershipWanted = false

    /**
     * Grant (wanted=true) or revoke (wanted=false) USB ownership. Called from
     * the supervisor's ownership callback, which fires on native supervisor
     * threads - the USB work is hopped onto the main looper here. Grant opens
     * the device immediately when it is present and permitted (the permission
     * flow / next attach broadcast picks it up otherwise); revoke cancels
     * pending open retries and closes the device, releasing the interface
     * claim for the next owner.
     */
    fun setOwnershipWanted(wanted: Boolean) {
        mainHandler.post {
            if (ownershipWanted == wanted) return@post
            ownershipWanted = wanted
            Log.d("UsbEndpointManager", "Supervisor USB ownership -> $wanted")
            if (wanted) {
                val device = findTargetDevice()
                if (device == null) {
                    Log.d("UsbEndpointManager", "Ownership granted but no device attached - waiting for attach broadcast")
                    return@post
                }
                if (usbManager.hasPermission(device)) {
                    if (!openDevice(device)) scheduleOpenRetry(attempt = 0)
                } else if (!permissionWatchActive) {
                    watchPermissionAndOpen(device)
                }
            } else {
                openRetryGeneration++
                closeDevice()
            }
        }
    }

    /**
     * Skyle Link usb_capable seed: whether this app may claim the tracker. True
     * unless a tracker is attached right now WITHOUT the permission - the only
     * state that positively says "not capable". With no tracker attached the
     * permission is unknowable (Android grants it per device instance) and the
     * manifest route grants it on attach, so the host-owning app counts as
     * capable and binds the hub up front; a later explicit denial revokes it.
     * No claim, no dialog.
     */
    fun isUsbCapable(): Boolean {
        val device = findTargetDevice() ?: return true
        return usbManager.hasPermission(device)
    }

    /**
     * The single ownership choke point for "permission is ready, open now"
     * paths. Without a grant the permission result is only reported upward
     * (usb_capable) and the open is left to a later setOwnershipWanted(true).
     */
    private fun openIfOwnershipWanted(device: UsbDevice) {
        if (!ownershipWanted) {
            Log.d("UsbEndpointManager", "Permission ready for ${device.deviceName} but USB ownership not granted - not opening")
            return
        }
        if (!openDevice(device)) scheduleOpenRetry(attempt = 0)
    }

    private val ACTION_USB_PERMISSION = "${context.packageName}.USB_PERMISSION"
    private val USB_PERMISSION_REQUEST_CODE = 0

    private fun findTargetDevice(): UsbDevice? =
        usbManager.deviceList.values.firstOrNull { it.vendorId == targetVendorId && it.productId == targetProductId }

    /** True when the open connection belongs to exactly this device instance. */
    private fun isConnectedTo(device: UsbDevice): Boolean = synchronized(connectionLock) {
        isConnected && connectedDevice?.deviceName == device.deviceName
    }

    /**
     * Re-enter the permission/open path for a tracker that is attached but not
     * open - the scan registerReceiver runs at startup, which is what an app
     * restart used to be needed for. Called on every engine attach (opening the
     * app). No-op while the device is open or a permission watch is running.
     */
    fun recheckAttachedDevice() {
        mainHandler.post {
            val device = findTargetDevice() ?: return@post
            if (isConnectedTo(device) || permissionWatchActive) return@post
            Log.d("UsbEndpointManager", "Recheck: ${device.deviceName} attached but not open - re-entering the open path")
            watchPermissionAndOpen(device)
        }
    }

    // Watch hasPermission() until the grant lands, then open. First the
    // manifest-routed UsbAttachActivity grant: when USB_DEVICE_ATTACHED fires,
    // Android routes the intent to UsbAttachActivity and grants our package USB
    // permission - but that grant lands a few hundred ms after the runtime
    // broadcast does (and only after the user confirmed the system's attach
    // dialog, unless "Use by default" is set). Calling requestPermission() in
    // that window races the manifest path, pops a second (non-persistent) dialog
    // on top of the system one, and corrupts the requestingPermission flag.
    // Polling lets the manifest grant arrive first.
    //
    // After the explicit request the watch goes on at a slow rate while the
    // device stays attached: the system's attach dialog still grants when it is
    // confirmed after our window closed, and nothing broadcasts that grant to
    // us - the response to our own request can be lost with its dialog, or be a
    // "denied" from dismissing the duplicate. Stopping at the request left a
    // permitted tracker closed until the app was restarted.
    private fun watchPermissionAndOpen(device: UsbDevice) {
        permissionWatchActive = true
        pollPermission(device, ++permissionWatchGeneration, attempt = 0)
    }

    private fun pollPermission(device: UsbDevice, generation: Int, attempt: Int) {
        if (generation != permissionWatchGeneration) return
        // Compare against THIS device instance: a lingering connection to a
        // previous enumeration of the tracker (device re-enumerated after a
        // firmware reset, DETACHED not processed yet) must not abort the chain
        // for the new instance - openDevice tears the stale one down.
        if (isConnectedTo(device)) {
            permissionWatchActive = false
            return
        }
        if (usbManager.deviceList.values.none { it.deviceName == device.deviceName }) {
            Log.d("UsbEndpointManager", "Device ${device.deviceName} gone - stopping permission watch (attach broadcast restarts it)")
            permissionWatchActive = false
            return
        }
        if (usbManager.hasPermission(device)) {
            Log.d("UsbEndpointManager", "USB permission present after $attempt poll(s)")
            permissionWatchActive = false
            onUsbCapableChanged(true)
            openIfOwnershipWanted(device)
            return
        }
        if (attempt == GRANT_POLL_MAX_ATTEMPTS) {
            // Manifest route did not happen (nobody confirmed the system dialog
            // yet, or the device was already plugged in at app startup on a
            // fresh install). Fall back to an explicit permission request so the
            // user is at least prompted.
            Log.d("UsbEndpointManager", "Manifest grant not there after ${GRANT_POLL_MAX_ATTEMPTS * GRANT_POLL_INTERVAL_MS}ms, falling back to requestPermission() - watching for the grant from here on")
            requestPermissionAndOpen(device)
        }
        val delay = if (attempt < GRANT_POLL_MAX_ATTEMPTS) GRANT_POLL_INTERVAL_MS else PERMISSION_WATCH_INTERVAL_MS
        mainHandler.postDelayed({ pollPermission(device, generation, attempt + 1) }, delay)
    }

    private fun requestPermissionAndOpen(device: UsbDevice) {
        Log.d("UsbEndpointManager", "requestPermissionAndOpen called - requestingPermission=$requestingPermission, isConnected=$isConnected")

        if (requestingPermission || isConnectedTo(device)) {
            Log.d("UsbEndpointManager", "Already requesting permission or connected, ignoring request")
            return
        }
        requestingPermission = true

        // Check if permission is already granted
        if (usbManager.hasPermission(device)) {
            Log.d("UsbEndpointManager", "Permission already granted")
            requestingPermission = false
            onUsbCapableChanged(true)
            openIfOwnershipWanted(device)
            return
        }

        Log.d("UsbEndpointManager", "Requesting permission for device")
        // The intent must stay mutable so the system can attach EXTRA_DEVICE /
        // EXTRA_PERMISSION_GRANTED. Below S mutability is the default and
        // FLAG_MUTABLE does not exist yet.
        val pendingIntentFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val permissionIntent = PendingIntent.getBroadcast(
            context,
            USB_PERMISSION_REQUEST_CODE,
            Intent(ACTION_USB_PERMISSION).apply {
                setPackage(context.packageName)
            },
            pendingIntentFlags
        )
        try {
            usbManager.requestPermission(device, permissionIntent)
        } catch (e: Exception) {
            // Stale device object (unplugged mid-flow): reset so the next
            // attach can request again.
            Log.w("UsbEndpointManager", "requestPermission failed: ${e.message}")
            requestingPermission = false
        }
    }

    /**
     * Retry the open path with backoff. Re-resolves the current device
     * instance each attempt (the triggering object may be stale after a
     * re-enumeration) and re-enters the grant flow when permission is missing.
     */
    private fun scheduleOpenRetry(attempt: Int) {
        val generation = if (attempt == 0) ++openRetryGeneration else openRetryGeneration
        val delay = minOf(OPEN_RETRY_BASE_DELAY_MS * (attempt + 1), OPEN_RETRY_MAX_DELAY_MS)
        Log.d("UsbEndpointManager", "Retrying open in ${delay}ms (attempt ${attempt + 1})")
        mainHandler.postDelayed({
            if (generation != openRetryGeneration) return@postDelayed
            if (!ownershipWanted) {
                Log.d("UsbEndpointManager", "USB ownership revoked - stopping open retries")
                return@postDelayed
            }
            val current = findTargetDevice()
            if (current == null) {
                Log.d("UsbEndpointManager", "Target device gone - stopping open retries (attach broadcast restarts them)")
                return@postDelayed
            }
            if (isConnectedTo(current)) return@postDelayed
            if (usbManager.hasPermission(current)) {
                if (!openDevice(current)) scheduleOpenRetry(attempt + 1)
            } else if (!permissionWatchActive) {
                watchPermissionAndOpen(current)
            }
        }, delay)
    }

    // Typed getParcelableExtra needs API 33; the untyped one is deprecated there.
    private fun usbDeviceExtra(intent: Intent): UsbDevice? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
        }

    private val usbReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            Log.d("UsbEndpointManager", "Received intent: ${intent?.action}")

            when (intent?.action) {
                UsbManager.ACTION_USB_DEVICE_ATTACHED -> {
                    val device = usbDeviceExtra(intent)
                    device?.let {
                        Log.d("UsbEndpointManager", "Attached: ${it.deviceName}, vendorId=${it.vendorId}, productId=${it.productId}")
                        // logUsbDevice(it)
                        if (it.vendorId == targetVendorId && it.productId == targetProductId) {
                            watchPermissionAndOpen(device)
                        }
                    }
                }
                UsbManager.ACTION_USB_DEVICE_DETACHED -> {
                    val device = usbDeviceExtra(intent)
                    device?.let {
                        Log.d("UsbEndpointManager", "Detached: ${it.deviceName}, vendorId=${it.vendorId}, productId=${it.productId}")
                        // logUsbDevice(it)
                        if (it.vendorId == targetVendorId && it.productId == targetProductId) {
                            Log.d("UsbEndpointManager", "Target device detached, closing connection and resetting state")
                            requestingPermission = false
                            openRetryGeneration++
                            closeDevice()
                            // Deliberately NO usb_capable push: an unplug is not a
                            // permission change. Pushing false here made the
                            // supervisor hand the hub over on every unplug and
                            // re-elect on attach; left alone, the hub keeps serving
                            // STATE and the attach -> grant -> open path brings the
                            // link back without an election.
                        }
                    }
                }
                ACTION_USB_PERMISSION -> {
                    synchronized(this) {
                        Log.d("UsbEndpointManager", "=== PERMISSION RESPONSE RECEIVED ===")
                        var device = usbDeviceExtra(intent)
                        // Our request's dialog answers "denied" when it is dismissed
                        // even though the system's attach dialog granted the
                        // permission meanwhile - the actual permission decides.
                        val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false) ||
                            (device != null && usbManager.hasPermission(device))

                        Log.d("UsbEndpointManager", "Permission response - device: ${device?.deviceName}, granted: $granted")

                        if (granted && device != null) {
                            Log.d("UsbEndpointManager", "USB permission granted")
                            onUsbCapableChanged(true)
                            openIfOwnershipWanted(device)
                        } else {
                            if (device == null) {
                                Log.w("UsbEndpointManager", "USB permission response received but device is null (even with fallback)")
                            } else {
                                Log.w("UsbEndpointManager", "USB permission denied by user")
                                onUsbCapableChanged(false)
                            }
                        }
                        // Always reset flag after permission response
                        requestingPermission = false
                    }
                }
            }
        }
    }


    fun registerReceiver() {
        val usbConnectionFilter = IntentFilter()
        usbConnectionFilter.addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED)
        usbConnectionFilter.addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
        usbConnectionFilter.addAction(ACTION_USB_PERMISSION)

        // RECEIVER_NOT_EXPORTED is mandatory for runtime receivers with custom
        // actions from targetSdk 34 on; the flagged overload needs API 33. The
        // system USB broadcasts and the own-package permission broadcast are
        // still delivered to a non-exported receiver.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(usbReceiver, usbConnectionFilter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(usbReceiver, usbConnectionFilter)
        }

        val deviceList: HashMap<String, UsbDevice> = usbManager.deviceList
        deviceList.values.forEach {
            if (it.vendorId == targetVendorId && it.productId == targetProductId) {
                // Device already plugged in at startup. If the user previously checked
                // "Use by default", hasPermission() is already true and openDevice runs
                // immediately. Otherwise the watch falls back to requestPermission().
                watchPermissionAndOpen(it)
            }
        }
    }

    fun unregisterReceiver() {
        try {
            context.unregisterReceiver(usbReceiver)
        } catch (e: IllegalArgumentException) {
            // Receiver was not registered
            Log.w("UsbEndpointManager", "Receiver was not registered: ${e.message}")
        }
    }

    fun connect(): Boolean {
        Log.d("UsbEndpointManager", "connect() called - isConnected=$isConnected, requestingPermission=$requestingPermission")

        // If already connected, return true
        val device: UsbDevice?
        synchronized(connectionLock) {
            if (isConnected) {
                device = connectedDevice
            } else {
                device = null
            }
        }

        if (device != null) {
            Log.d("UsbEndpointManager", "Already connected, notifying callback")
            onDeviceConnected(device)
            return true
        }

        // Scan for target device
        val deviceList: HashMap<String, UsbDevice> = usbManager.deviceList

        for (targetDevice in deviceList.values) {
            if (targetDevice.vendorId == targetVendorId && targetDevice.productId == targetProductId) {
                Log.d("UsbEndpointManager", "Found target device: ${targetDevice.deviceName}")
                requestPermissionAndOpen(targetDevice)
                return true
            }
        }

        // No target device found
        Log.d("UsbEndpointManager", "No target device found for connection")
        return false
    }

    fun disconnect() {
        closeDevice()
    }

    /** Returns true when the device (or the same instance, via a racing caller) ends up open. */
    private fun openDevice(device: UsbDevice): Boolean {
        Log.d("UsbEndpointManager", "openDevice called - requestingPermission=$requestingPermission, isConnected=$isConnected")

        // A lingering connection to a PREVIOUS enumeration of the tracker
        // (firmware reset re-enumerates faster than the DETACHED broadcast is
        // processed) blocks the open below - tear it down first. Must happen
        // outside connectionLock: closeDevice takes the transfer locks first
        // (lock order readLock -> writeLock -> connectionLock).
        val staleName = synchronized(connectionLock) {
            val current = connectedDevice
            if (connection != null && current != null && current.deviceName != device.deviceName) current.deviceName else null
        }
        if (staleName != null) {
            Log.d("UsbEndpointManager", "Closing stale connection to $staleName before opening ${device.deviceName}")
            closeDevice()
        }

        try {
            synchronized(connectionLock) {
                // Guard against racing callers (e.g. initial scan + attach broadcast +
                // multiple plugin instances) all trying to open the same device. The
                // first one through wins; later callers see a live connection and bail.
                if (connection != null) {
                    Log.d("UsbEndpointManager", "openDevice: already have an open connection, skipping")
                    return true
                }
                connection = usbManager.openDevice(device)
                if (connection == null) {
                    Log.e("UsbEndpointManager", "Failed to open USB device connection")
                    requestingPermission = false
                    return false
                }
                connectedDevice = device

                // 0 is HID
                // 1 is iAP / USB raw
                val usbInterface = device.getInterface(1)
                val claimResult = connection?.claimInterface(usbInterface, true)
                if (claimResult != true) {
                    Log.e("UsbEndpointManager", "Failed to claim USB interface 1 (result=$claimResult)")
                    connection?.close()
                    connection = null
                    connectedDevice = null
                    requestingPermission = false
                    return false
                }

                for (i in 0 until usbInterface.endpointCount) {
                    val ep = usbInterface.getEndpoint(i)
                    if (ep.direction == UsbConstants.USB_DIR_IN) {
                        endpointIn = ep
                        Log.d("UsbEndpointManager", "Found IN endpoint: address=0x${ep.address.toString(16)}, maxPacketSize=${ep.maxPacketSize}")
                    }
                    if (ep.direction == UsbConstants.USB_DIR_OUT) {
                        endpointOut = ep
                        Log.d("UsbEndpointManager", "Found OUT endpoint: address=0x${ep.address.toString(16)}, maxPacketSize=${ep.maxPacketSize}")
                    }
                }

                if (endpointIn == null || endpointOut == null) {
                    Log.e("UsbEndpointManager", "Failed to find required endpoints (IN=${endpointIn != null}, OUT=${endpointOut != null})")
                    connection?.releaseInterface(usbInterface)
                    connection?.close()
                    connection = null
                    endpointIn = null
                    endpointOut = null
                    connectedDevice = null
                    requestingPermission = false
                    return false
                }

                Log.d("UsbEndpointManager", "Successfully opened device: ${device.deviceName}, vendorId=${device.vendorId}, productId=${device.productId}")
                requestingPermission = false
            }

            // Call callbacks outside of lock to avoid potential deadlocks
            mainHandler.post {
                onDeviceConnected(device)
                onOpenedSession()
            }
            return true
        } catch (e: Exception) {
            Log.e("UsbEndpointManager", "Exception in openDevice: ${e.message}", e)
            synchronized(readLock) {
                synchronized(writeLock) {
                    synchronized(connectionLock) {
                        closeDeviceInternal()
                        requestingPermission = false
                    }
                }
            }
            return false
        }
    }

    private fun closeDevice() {
        Log.d("UsbEndpointManager", "closeDevice called - isConnected=$isConnected")

        val device: UsbDevice?
        // Take both transfer locks (readLock -> writeLock -> connectionLock) so no
        // bulkTransfer is in flight when the native connection is closed.
        // Worst-case wait: one read timeout (5ms) + one write timeout (20ms).
        synchronized(readLock) {
            synchronized(writeLock) {
                synchronized(connectionLock) {
                    if (!isConnected) return

                    device = connectedDevice
                    closeDeviceInternal()
                }
            }
        }

        // Call callback outside of lock to avoid potential deadlocks
        device?.let { mainHandler.post { onDeviceDisconnected(it) } }

        Log.d("UsbEndpointManager", "closeDevice completed - all state reset")
    }

    private fun closeDeviceInternal() {
        // Must be called with readLock, writeLock and connectionLock held
        // (see closeDevice) so no bulkTransfer can be using the connection.
        val request = readRequest
        if (request != null && readRequestQueued) {
            try {
                request.cancel()
            } catch (e: Exception) {
                Log.w("UsbEndpointManager", "Error cancelling read request: ${e.message}")
            }
        }
        try {
            connection?.close()
        } catch (e: Exception) {
            Log.w("UsbEndpointManager", "Error closing connection: ${e.message}")
        }
        // After the connection: closing it drops the cancelled URB in the kernel
        try {
            request?.close()
        } catch (e: Exception) {
            Log.w("UsbEndpointManager", "Error closing read request: ${e.message}")
        }
        readRequest = null
        readRequestQueued = false
        readDataReady = false

        // Reset all connection state
        connection = null
        endpointIn = null
        endpointOut = null
        connectedDevice = null
    }

    override fun read(buffer: ByteArray, timeout: Int): Int {
        if (buffer.isEmpty()) return 0

        // Hold readLock for the entire bulkTransfer so closeDevice() (which takes
        // both transfer locks before closing) can never free the native connection
        // under an in-flight transfer. The connection/endpoint snapshot is taken
        // under connectionLock, but the transfer itself deliberately does NOT hold
        // connectionLock: writes run concurrently under their own writeLock.
        synchronized(readLock) {
            val ep: UsbEndpoint
            val conn: UsbDeviceConnection
            synchronized(connectionLock) {
                if (!isConnected) return -1
                ep = endpointIn ?: return -1
                conn = connection ?: return -1
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                return try {
                    queuedRead(conn, ep, buffer, timeout)
                } catch (e: Exception) {
                    Log.e("UsbEndpointManager", "read() exception: ${e.message}", e)
                    dropReadRequest()
                    -1
                }
            }

            return try {
                val len = conn.bulkTransfer(ep, buffer, buffer.size, timeout)
                // Android bulkTransfer returns -1 for both timeouts and actual errors.
                // We cannot distinguish them here, so return 0 (timeout) when still connected.
                // Dead links are detected by the C library via consecutive send-thread
                // write failures and the RX-staleness timeout.
                when {
                    len > 0 -> len
                    len == 0 -> 0
                    else -> if (isConnected) 0 else -1
                }
            } catch (e: Exception) {
                Log.e("UsbEndpointManager", "read() exception: ${e.message}", e)
                -1
            }
        }
    }

    // Called with readLock held. Returns bytes copied, 0 when nothing completed within the timeout.
    @TargetApi(Build.VERSION_CODES.O)
    private fun queuedRead(conn: UsbDeviceConnection, ep: UsbEndpoint, buffer: ByteArray, timeout: Int): Int {
        if (readDataReady) return drainReadBuffer(buffer)

        val request = readRequest ?: UsbRequest().also {
            if (!it.initialize(conn, ep)) {
                it.close()
                return if (isConnected) 0 else -1
            }
            readRequest = it
        }

        if (!readRequestQueued) {
            val bytes = readByteBuffer?.takeIf { it.capacity() >= buffer.size } ?: ByteBuffer.allocateDirect(buffer.size).also { readByteBuffer = it }
            bytes.clear()
            bytes.limit(buffer.size)
            if (!request.queue(bytes)) return if (isConnected) 0 else -1
            readRequestQueued = true
        }

        val completed = try {
            conn.requestWait(timeout.toLong())
        } catch (e: TimeoutException) {
            return 0  // the request stays queued for the next call
        }
        if (completed == null) {
            // The wait itself failed (device gone): the request's state is unknown, start over
            dropReadRequest()
            return if (isConnected) 0 else -1
        }
        if (completed !== request) return 0  // nothing else queues requests on this connection

        readRequestQueued = false
        readByteBuffer?.flip()  // position = bytes received
        readDataReady = true
        return drainReadBuffer(buffer)
    }

    private fun drainReadBuffer(buffer: ByteArray): Int {
        val bytes = readByteBuffer ?: return 0.also { readDataReady = false }
        val n = minOf(bytes.remaining(), buffer.size)
        bytes.get(buffer, 0, n)
        if (!bytes.hasRemaining()) readDataReady = false
        return n
    }

    // Called with readLock held. readRequest is only ever created on the API 26+ queuedRead path.
    @TargetApi(Build.VERSION_CODES.O)
    private fun dropReadRequest() {
        val request = readRequest ?: return
        if (readRequestQueued) {
            try {
                request.cancel()
            } catch (e: Exception) {
                Log.w("UsbEndpointManager", "Error cancelling read request: ${e.message}")
            }
            // cancel() only asks the kernel to abort the URB; in AOSP libusbhost the kernel still
            // owns that URB - and the direct ByteBuffer it writes into - until it is reaped via
            // requestWait(). Closing the UsbRequest first frees native memory the pending URB still
            // references, so a later requestWait/kernel completion corrupts the heap (use-after-free).
            // Reap it here with a bounded wait before close(). The connection stays open while this
            // runs (closeDevice() can only close it under readLock, which we hold); if it is already
            // gone the wait throws/returns and we fall through to close. closeDeviceInternal() does
            // this implicitly by closing the connection (which discards queued URBs) before close().
            val conn = synchronized(connectionLock) { connection }
            if (conn != null) {
                try {
                    conn.requestWait(READ_REAP_TIMEOUT_MS)
                } catch (e: Exception) {
                    Log.w("UsbEndpointManager", "Reaping cancelled read request failed: ${e.message}")
                }
            }
        }
        try {
            request.close()
        } catch (e: Exception) {
            Log.w("UsbEndpointManager", "Error closing read request: ${e.message}")
        }
        readRequest = null
        readRequestQueued = false
        readDataReady = false
    }

    override fun write(data: ByteArray): Int {
        if (data.isEmpty()) return 0

        // See read() for the locking scheme. Writes hold only writeLock during
        // the transfer so a write blocked on its timeout never starves reads.
        synchronized(writeLock) {
            val ep: UsbEndpoint
            val conn: UsbDeviceConnection
            synchronized(connectionLock) {
                if (!isConnected) return -1
                ep = endpointOut ?: return -1
                conn = connection ?: return -1
            }

            return try {
                conn.bulkTransfer(ep, data, data.size, WRITE_TIMEOUT_MS)
            } catch (e: Exception) {
                Log.e("UsbEndpointManager", "write() exception: ${e.message}", e)
                -1
            }
        }
    }

    override fun isDeviceConnected(): Boolean {
        return isConnected
    }

    fun logUsbDevice(device: UsbDevice) {
        Log.d("UsbEndpointManager", "------ USB Device Info ------")
        Log.d("UsbEndpointManager", "Device Name: ${device.deviceName}")
        Log.d("UsbEndpointManager", "Vendor ID: ${device.vendorId}")
        Log.d("UsbEndpointManager", "Product ID: ${device.productId}")
        Log.d("UsbEndpointManager", "Device ID: ${device.deviceId}")
        Log.d("UsbEndpointManager", "Device Class: ${device.deviceClass}")
        Log.d("UsbEndpointManager", "Device Subclass: ${device.deviceSubclass}")
        Log.d("UsbEndpointManager", "Device Protocol: ${device.deviceProtocol}")
        Log.d("UsbEndpointManager", "Manufacturer Name: ${device.manufacturerName}")
        Log.d("UsbEndpointManager", "Product Name: ${device.productName}")
        Log.d("UsbEndpointManager", "Serial Number: ${device.serialNumber}")
        Log.d("UsbEndpointManager", "Configuration Count: ${device.configurationCount}")
        Log.d("UsbEndpointManager", "Interface Count: ${device.interfaceCount}")
        for (i in 0 until device.interfaceCount) {
            val intf = device.getInterface(i)
            Log.d("UsbEndpointManager", "  Interface $i: class=${intf.interfaceClass}, subclass=${intf.interfaceSubclass}, protocol=${intf.interfaceProtocol}, endpointCount=${intf.endpointCount}")
            for (j in 0 until intf.endpointCount) {
                val ep = intf.getEndpoint(j)
                Log.d("UsbEndpointManager", "    Endpoint $j: address=${ep.address}, attributes=${ep.attributes}, direction=${ep.direction}, type=${ep.type}, maxPacketSize=${ep.maxPacketSize}")
            }
        }
        Log.d("UsbEndpointManager", "-----------------------------")
    }
}