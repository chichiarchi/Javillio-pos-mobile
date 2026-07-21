package com.example.javillo_pos

import android.content.ContentValues
import android.net.Uri
import android.provider.MediaStore
import java.io.File
import java.io.FileInputStream
import java.io.OutputStream
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbEndpoint
import android.hardware.usb.UsbInterface
import android.hardware.usb.UsbManager
import android.media.AudioManager
import android.media.ToneGenerator
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothSocket
import java.util.UUID

class MainActivity : FlutterActivity() {
    private val BEEP_CHANNEL = "com.example.javillo_pos/beep"
    private val PRINTER_CHANNEL = "com.example.javillo_pos/printer"
    private val ACTION_USB_PERMISSION = "com.example.javillo_pos.USB_PERMISSION"
    private val SPP_UUID: UUID = UUID.fromString("00001101-0000-1000-8000-00805F9B34FB")
    
    private var toneGen: ToneGenerator? = null
    private var pendingPrintBytes: ByteArray? = null
    private var pendingPrintResult: MethodChannel.Result? = null

    private val usbReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val action = intent.action
            if (ACTION_USB_PERMISSION == action) {
                synchronized(this) {
                    val device: UsbDevice? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        intent.getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice::class.java)
                    } else {
                        @Suppress("DEPRECATION")
                        intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
                    }
                    if (intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)) {
                        device?.let {
                            printToDevice(it)
                        }
                    } else {
                        pendingPrintResult?.error("ERR_USB_PERMISSION", "Permission denied for USB device", null)
                        clearPendingPrint()
                    }
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val filter = IntentFilter(ACTION_USB_PERMISSION)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(usbReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(usbReceiver, filter)
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        try {
            toneGen?.release()
            toneGen = null
        } catch (e: Exception) {}
        try {
            unregisterReceiver(usbReceiver)
        } catch (e: Exception) {
            // ignore
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        try {
            toneGen = ToneGenerator(AudioManager.STREAM_MUSIC, 100)
        } catch (e: Exception) {
            // ignore
        }

        val FILE_CHANNEL = "com.example.javillo_pos/file_export"
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FILE_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "exportToDownloads") {
                val sourceFilePath = call.argument<String>("sourcePath")
                val fileName = call.argument<String>("fileName")
                if (sourceFilePath == null || fileName == null) {
                    result.error("ERR_INVALID_ARGS", "Missing sourcePath or fileName", null)
                    return@setMethodCallHandler
                }

                val sourceFile = File(sourceFilePath)
                if (!sourceFile.exists()) {
                    result.error("ERR_FILE_NOT_FOUND", "Source file does not exist", null)
                    return@setMethodCallHandler
                }

                try {
                    val resolver = contentResolver
                    val contentValues = ContentValues().apply {
                        put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
                        put(MediaStore.MediaColumns.MIME_TYPE, "application/x-sqlite3")
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            put(MediaStore.MediaColumns.RELATIVE_PATH, "Download/")
                        }
                    }

                    val uri: Uri? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, contentValues)
                    } else {
                        @Suppress("DEPRECATION")
                        val downloadsDir = android.os.Environment.getExternalStoragePublicDirectory(android.os.Environment.DIRECTORY_DOWNLOADS)
                        val targetFile = File(downloadsDir, fileName)
                        val targetUri = Uri.fromFile(targetFile)
                        downloadsDir.mkdirs()
                        targetUri
                    }

                    if (uri == null) {
                        result.error("ERR_URI_CREATION", "Failed to create destination uri", null)
                        return@setMethodCallHandler
                    }

                    val outputStream: OutputStream? = resolver.openOutputStream(uri)
                    if (outputStream == null) {
                        result.error("ERR_STREAM_OPEN", "Failed to open output stream", null)
                        return@setMethodCallHandler
                    }

                    val inputStream = FileInputStream(sourceFile)
                    val buf = ByteArray(1024)
                    var len: Int
                    while (inputStream.read(buf).also { len = it } > 0) {
                        outputStream.write(buf, 0, len)
                    }
                    inputStream.close()
                    outputStream.flush()
                    outputStream.close()

                    result.success(true)
                } catch (e: Exception) {
                    result.error("ERR_EXPORT_FAILED", e.message, null)
                }
            } else {
                result.notImplemented()
            }
        }
        
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BEEP_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "playBeep") {
                try {
                    if (toneGen == null) {
                        toneGen = ToneGenerator(AudioManager.STREAM_NOTIFICATION, 100)
                    }
                    toneGen?.startTone(ToneGenerator.TONE_PROP_BEEP, 150)
                    result.success(null)
                } catch (e: Exception) {
                    result.error("ERR_PLAY_BEEP", e.message, null)
                }
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PRINTER_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "printRaw" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val preferredBtAddress = call.argument<String>("preferredBtAddress")
                    if (bytes == null) {
                        result.error("ERR_INVALID_ARGS", "Bytes argument is null", null)
                        return@setMethodCallHandler
                    }
                    
                    val usbManager = getSystemService(Context.USB_SERVICE) as UsbManager
                    val usbPrinter = findPrinterDevice(usbManager)
                    
                    // Priority 1: USB OTG Printer always takes highest priority when connected
                    if (usbPrinter != null) {
                        if (usbManager.hasPermission(usbPrinter)) {
                            pendingPrintBytes = bytes
                            pendingPrintResult = result
                            printToDevice(usbPrinter)
                        } else {
                            pendingPrintBytes = bytes
                            pendingPrintResult = result
                            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                            } else {
                                PendingIntent.FLAG_UPDATE_CURRENT
                            }
                            val permissionIntent = PendingIntent.getBroadcast(
                                this, 
                                0, 
                                Intent(ACTION_USB_PERMISSION), 
                                flags
                            )
                            usbManager.requestPermission(usbPrinter, permissionIntent)
                        }
                        return@setMethodCallHandler
                    }

                    // Priority 2: Fallback to remembered/paired Bluetooth printer
                    val btPrinter = findBluetoothPrinterDevice(preferredBtAddress)
                    if (btPrinter != null) {
                        printToBluetoothDevice(btPrinter, bytes, result)
                        return@setMethodCallHandler
                    }

                    result.error("ERR_PRINTER_NOT_FOUND", "No USB printer connected and no active paired Bluetooth printer found. Please connect printer via USB OTG or pair/select your Bluetooth printer (Vozy G80) in settings.", null)
                }
                "getPairedBluetoothDevices" -> {
                    try {
                        val bluetoothAdapter = BluetoothAdapter.getDefaultAdapter()
                        if (bluetoothAdapter == null) {
                            result.error("ERR_BT_NOT_SUPPORTED", "Bluetooth is not supported on this device.", null)
                            return@setMethodCallHandler
                        }
                        if (!bluetoothAdapter.isEnabled) {
                            result.error("ERR_BT_DISABLED", "Bluetooth is currently turned OFF. Please turn ON Bluetooth in your device settings.", null)
                            return@setMethodCallHandler
                        }
                        var pairedDevices: Set<BluetoothDevice> = emptySet()
                        try {
                            pairedDevices = bluetoothAdapter.bondedDevices ?: emptySet()
                        } catch (e: SecurityException) {
                            result.error("ERR_BT_PERMISSION", "Bluetooth permission is required. Please grant Nearby Devices / Bluetooth permission in Android App Settings.", null)
                            return@setMethodCallHandler
                        } catch (e: Exception) {
                            pairedDevices = emptySet()
                        }

                        val deviceList = pairedDevices.map { dev ->
                            var dName: String? = null
                            try {
                                dName = dev.name
                            } catch (_: Exception) {}
                            mapOf(
                                "name" to ((if (dName.isNullOrBlank()) null else dName) ?: dev.address ?: "Bluetooth Printer"),
                                "address" to dev.address
                            )
                        }
                        result.success(deviceList)
                    } catch (e: Exception) {
                        result.error("ERR_BT_FETCH", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun findPrinterDevice(usbManager: UsbManager): UsbDevice? {
        val deviceList = usbManager.deviceList
        for (device in deviceList.values) {
            val devName = (device.deviceName ?: "").lowercase()
            val prodName = (device.productName ?: "").lowercase()

            // Explicitly exclude USB scanners, HID input devices, keyboards, and barcode readers
            if (devName.contains("scanner") || prodName.contains("scanner") || 
                devName.contains("barcode") || prodName.contains("barcode") ||
                devName.contains("keyboard") || prodName.contains("keyboard") ||
                devName.contains("reader") || prodName.contains("reader")) {
                continue
            }

            // Priority 1: Check if any interface belongs to USB Printer Class (Class 7)
            for (i in 0 until device.interfaceCount) {
                val intf = device.getInterface(i)
                if (intf.interfaceClass == UsbConstants.USB_CLASS_PRINTER) {
                    return device
                }
            }

            // Priority 2: Match printer product/device name keywords
            if (devName.contains("printer") || prodName.contains("printer") || 
                prodName.contains("xprinter") || prodName.contains("xp-58") || 
                prodName.contains("vozy") || prodName.contains("g80") || 
                prodName.contains("xp-80") || prodName.contains("pos")) {
                return device
            }
        }
        return null
    }

    private fun findBluetoothPrinterDevice(preferredAddress: String? = null): BluetoothDevice? {
        val bluetoothAdapter = BluetoothAdapter.getDefaultAdapter() ?: return null
        if (!bluetoothAdapter.isEnabled) return null
        
        val pairedDevices: Set<BluetoothDevice> = try {
            bluetoothAdapter.bondedDevices ?: emptySet()
        } catch (e: Exception) {
            emptySet()
        }

        if (pairedDevices.isEmpty()) return null

        // Try matching remembered/saved Bluetooth MAC address first
        if (!preferredAddress.isNullOrEmpty()) {
            val preferred = pairedDevices.find { it.address.equals(preferredAddress, ignoreCase = true) }
            if (preferred != null) return preferred
        }

        // Match thermal printer keywords
        for (device in pairedDevices) {
            var name = ""
            try {
                name = (device.name ?: "").lowercase()
            } catch (_: Exception) {}
            if (name.contains("printer") || name.contains("vozy") || name.contains("g80") || name.contains("xprinter") || name.contains("xp-58") || name.contains("xp-80") || name.contains("pos") || name.contains("bluetooth") || name.contains("bt") || name.contains("rpp") || name.contains("mpt")) {
                return device
            }
        }
        if (pairedDevices.size == 1) {
            return pairedDevices.first()
        }
        return pairedDevices.firstOrNull()
    }

    private fun printToBluetoothDevice(device: BluetoothDevice, bytes: ByteArray, result: MethodChannel.Result) {
        pendingPrintBytes = bytes
        pendingPrintResult = result

        val executor = java.util.concurrent.Executors.newSingleThreadExecutor()
        executor.execute {
            var socket: BluetoothSocket? = null
            try {
                val bluetoothAdapter = BluetoothAdapter.getDefaultAdapter()
                try { bluetoothAdapter?.cancelDiscovery() } catch (_: Exception) {}

                socket = try {
                    device.createRfcommSocketToServiceRecord(SPP_UUID)
                } catch (e: Exception) {
                    device.createInsecureRfcommSocketToServiceRecord(SPP_UUID)
                }

                val connExecutor = java.util.concurrent.Executors.newSingleThreadExecutor()
                val targetSocket = socket
                val connectFuture = connExecutor.submit {
                    targetSocket?.connect()
                }

                try {
                    connectFuture.get(2500, java.util.concurrent.TimeUnit.MILLISECONDS)
                } catch (te: java.util.concurrent.TimeoutException) {
                    connectFuture.cancel(true)
                    try { targetSocket?.close() } catch (_: Exception) {}
                    connExecutor.shutdownNow()
                    runOnUiThread {
                        result.error("ERR_BLUETOOTH_TIMEOUT", "Printer unavailable. Please turn ON your Bluetooth printer (Vozy G80) and try again.", null)
                    }
                    return@execute
                } catch (ce: Exception) {
                    connExecutor.shutdownNow()
                    try { targetSocket?.close() } catch (_: Exception) {}
                    socket = null

                    // Quick fallback attempt via RFCOMM port 1 with 1.5s timeout
                    val fallbackExecutor = java.util.concurrent.Executors.newSingleThreadExecutor()
                    try {
                        val m = device.javaClass.getMethod("createRfcommSocket", Int::class.javaPrimitiveType)
                        val fbSocket = m.invoke(device, 1) as BluetoothSocket
                        socket = fbSocket
                        val fallbackFuture = fallbackExecutor.submit {
                            fbSocket.connect()
                        }
                        fallbackFuture.get(1500, java.util.concurrent.TimeUnit.MILLISECONDS)
                    } catch (re: Exception) {
                        try { socket?.close() } catch (_: Exception) {}
                        fallbackExecutor.shutdownNow()
                        runOnUiThread {
                            result.error("ERR_BLUETOOTH_CONNECT_FAILED", "Could not connect to printer. Please verify printer is turned ON and paired.", null)
                        }
                        return@execute
                    } finally {
                        fallbackExecutor.shutdown()
                    }
                } finally {
                    connExecutor.shutdown()
                }

                // Connected successfully! Write bytes to thermal printer
                val activeSocket = socket
                if (activeSocket != null && activeSocket.isConnected) {
                    val os = activeSocket.outputStream
                    os.write(bytes)
                    os.flush()
                    Thread.sleep(300)
                    runOnUiThread {
                        result.success(true)
                    }
                } else {
                    runOnUiThread {
                        result.error("ERR_BLUETOOTH_NOT_CONNECTED", "Bluetooth connection is not active.", null)
                    }
                }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error("ERR_BLUETOOTH_PRINT", "Bluetooth print failed: ${e.message ?: "Connection error"}", null)
                }
            } finally {
                try { socket?.close() } catch (_: Exception) {}
                runOnUiThread {
                    clearPendingPrint()
                }
                executor.shutdown()
            }
        }
    }

    private fun printToDevice(device: UsbDevice) {
        val bytes = pendingPrintBytes
        val result = pendingPrintResult
        if (bytes == null || result == null) return

        val usbManager = getSystemService(Context.USB_SERVICE) as UsbManager
        var printerInterface: UsbInterface? = null
        var endpointOut: UsbEndpoint? = null

        for (i in 0 until device.interfaceCount) {
            val intf = device.getInterface(i)
            if (intf.interfaceClass == UsbConstants.USB_CLASS_PRINTER) {
                printerInterface = intf
                break
            }
        }

        if (printerInterface == null && device.interfaceCount > 0) {
            printerInterface = device.getInterface(0)
        }

        if (printerInterface == null) {
            result.error("ERR_INTERFACE_NOT_FOUND", "USB printer interface not found", null)
            clearPendingPrint()
            return
        }

        for (i in 0 until printerInterface.endpointCount) {
            val ep = printerInterface.getEndpoint(i)
            if (ep.type == UsbConstants.USB_ENDPOINT_XFER_BULK && ep.direction == UsbConstants.USB_DIR_OUT) {
                endpointOut = ep
                break
            }
        }

        if (endpointOut == null) {
            result.error("ERR_ENDPOINT_NOT_FOUND", "USB printer bulk out endpoint not found", null)
            clearPendingPrint()
            return
        }

        Thread {
            var connection: UsbDeviceConnection? = null
            try {
                connection = usbManager.openDevice(device)
                if (connection == null) {
                    runOnUiThread {
                        result.error("ERR_OPEN_FAILED", "Failed to open USB device connection", null)
                    }
                    return@Thread
                }

                val claimed = connection.claimInterface(printerInterface, true)
                if (!claimed) {
                    runOnUiThread {
                        result.error("ERR_CLAIM_FAILED", "Failed to claim USB interface", null)
                    }
                    return@Thread
                }

                val transferResult = connection.bulkTransfer(endpointOut, bytes, bytes.size, 3000)
                connection.releaseInterface(printerInterface)
                
                runOnUiThread {
                    if (transferResult >= 0) {
                        result.success(true)
                    } else {
                        result.error("ERR_TRANSFER_FAILED", "USB transfer failed (code: $transferResult)", null)
                    }
                }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error("ERR_PRINT_EXCEPTION", e.message, null)
                }
            } finally {
                connection?.close()
                runOnUiThread {
                    clearPendingPrint()
                }
            }
        }.start()
    }

    private fun clearPendingPrint() {
        pendingPrintBytes = null
        pendingPrintResult = null
    }
}
