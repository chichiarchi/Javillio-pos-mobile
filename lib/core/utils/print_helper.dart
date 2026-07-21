import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:permission_handler/permission_handler.dart';
import '../database/database_helper.dart';

class EscPosGenerator {
  final List<int> bytes = [];

  void init() {
    bytes.addAll([0x1B, 0x40]); // ESC @ (Initialize printer)
  }

  void reset() {
    bytes.clear();
  }

  void text(String text, {bool bold = false, int align = 0, bool doubleHeight = false, bool doubleWidth = false}) {
    // Alignment: 0 = Left, 1 = Center, 2 = Right
    bytes.addAll([0x1B, 0x61, align]);
    
    // Bold
    bytes.addAll([0x1B, 0x45, bold ? 1 : 0]);

    // Font size / height / width
    int size = 0;
    if (doubleWidth) size |= 0x20;
    if (doubleHeight) size |= 0x10;
    bytes.addAll([0x1D, 0x21, size]);

    // Add text bytes
    bytes.addAll(utf8.encode(text));
    
    // Reset styles to default
    bytes.addAll([0x1B, 0x45, 0]); // bold off
    bytes.addAll([0x1D, 0x21, 0]); // size normal
  }

  void line(String text, {bool bold = false, int align = 0, bool doubleHeight = false, bool doubleWidth = false}) {
    this.text(text + '\n', bold: bold, align: align, doubleHeight: doubleHeight, doubleWidth: doubleWidth);
  }

  void feed(int lines) {
    bytes.addAll([0x1B, 0x64, lines]); // ESC d (Feed lines)
  }

  void cut() {
    bytes.addAll([0x1D, 0x56, 0x42, 0x00]); // GS V 66 0 (Feed and half cut)
  }
}

class ReceiptPrinter {
  static const _printerChannel = MethodChannel('com.example.javillo_pos/printer');

  static Future<List<Map<String, String>>> getPairedBluetoothDevices() async {
    if (Platform.isAndroid) {
      await [
        Permission.bluetoothConnect,
        Permission.bluetoothScan,
        Permission.bluetooth,
      ].request();
    }

    try {
      final List<dynamic>? res = await _printerChannel.invokeMethod('getPairedBluetoothDevices');
      if (res == null) return [];
      return res.map((item) => Map<String, String>.from(item as Map)).toList();
    } on PlatformException catch (e) {
      throw e.message ?? e.toString();
    } catch (e) {
      throw 'Failed to retrieve paired Bluetooth devices: $e';
    }
  }

  static Future<void> printTestPage() async {
    final preferredBtAddress = await DatabaseHelper.instance.getSetting('selected_bt_printer_address');
    final gen = EscPosGenerator();
    gen.init();
    gen.line("3J's Javillo", bold: true, align: 1, doubleWidth: true, doubleHeight: true);
    gen.line("THIS IS FOR CUSTOMER'S SALES SUMMARY ONLY", bold: true, align: 1);
    gen.line('------------------------------------------------', align: 1);
    gen.line('PRINTER TEST PAGE', bold: true, align: 1);
    gen.line('Priority: USB OTG -> Saved Bluetooth', align: 1);
    gen.line('Status: Connected & Operational', align: 1);
    gen.line('------------------------------------------------', align: 1);
    gen.line("THIS IS NOT AN OFFICIAL RECEIPT", bold: true, align: 1);
    gen.feed(3);
    gen.cut();

    final bytes = Uint8List.fromList(gen.bytes);
    try {
      await _printerChannel.invokeMethod('printRaw', {
        'bytes': bytes,
        'preferredBtAddress': preferredBtAddress,
      });
    } on PlatformException catch (e) {
      throw e.message ?? e.toString();
    } catch (e) {
      throw 'An unexpected print error occurred: $e';
    }
  }

  static Future<void> printReceipt({
    required int saleId,
    required String timestamp,
    required String cashier,
    required double totalAmount,
    required double amountPaid,
    required double balanceDue,
    required String? customerName,
    required List<Map<String, dynamic>> items,
    int paperWidth = 80, // Default to 80mm (Vozy G80 compatible: 48 columns)
  }) async {
    final preferredBtAddress = await DatabaseHelper.instance.getSetting('selected_bt_printer_address');
    final gen = EscPosGenerator();
    gen.init();

    // 80mm Vozy G80 standard Font A has 48 columns wide
    // 58mm printer has 32 columns wide
    final int maxCols = paperWidth == 80 ? 48 : 32;
    final String divider = '-' * maxCols;

    // Header Title (Bigger & Bolder)
    gen.line("3J's Javillo", bold: true, align: 1, doubleWidth: true, doubleHeight: true);
    
    // Explicit Disclaimer (Top)
    gen.line("THIS IS FOR CUSTOMER'S SALES SUMMARY ONLY", bold: true, align: 1);
    gen.line(divider, align: 1);

    // Metadata
    String dateStr = timestamp;
    try {
      dateStr = DateFormat('yyyy-MM-dd HH:mm').format(DateTime.parse(timestamp));
    } catch (_) {}
    gen.line('Receipt #: $saleId');
    gen.line('Date: $dateStr');
    gen.line('Cashier: $cashier');
    if (customerName != null && customerName.trim().isNotEmpty) {
      gen.line('Customer: $customerName');
    }
    gen.line(divider, align: 1);

    // Items Header
    final int qtyWidth = 4;
    final int priceWidth = maxCols == 48 ? 14 : 10;
    final int nameWidth = maxCols - qtyWidth - priceWidth;

    final headerQty = 'Qty '.padRight(qtyWidth);
    final headerPrice = 'Price'.padLeft(priceWidth);
    final headerName = 'Item'.padRight(nameWidth);
    gen.line('$headerQty$headerName$headerPrice', bold: true);
    gen.line(divider, align: 1);

    final commaFormatter = NumberFormat('#,##0.00', 'en_PH');
    String formatPrice(double amount) => commaFormatter.format(amount);

    // Items
    for (final item in items) {
      final qty = (item['quantity'] as num).toDouble();
      final price = (item['price'] as num).toDouble();
      final name = item['product_name'] as String;

      final qtyStr = qty.toStringAsFixed(0).padRight(qtyWidth);
      final priceStr = formatPrice(qty * price).padLeft(priceWidth);
      
      String nameStr = name;
      if (nameStr.length > nameWidth) {
        nameStr = nameStr.substring(0, nameWidth - 3) + '...';
      } else {
        nameStr = nameStr.padRight(nameWidth);
      }
      
      gen.line('$qtyStr$nameStr$priceStr');
    }
    gen.line(divider, align: 1);

    // Totals
    final change = amountPaid > totalAmount ? amountPaid - totalAmount : 0.0;
    
    final totalStr = formatPrice(totalAmount);
    final paidStr = formatPrice(amountPaid);
    final balanceStr = formatPrice(balanceDue);
    final changeStr = formatPrice(change);

    final int totalPad = maxCols - 7;
    final int paidPad = maxCols - 13;
    final int balancePad = maxCols - 13;
    final int changePad = maxCols - 8;

    gen.line('TOTAL: ${totalStr.padLeft(totalPad > 0 ? totalPad : 1)}', bold: true);
    gen.line('Amount Paid: ${paidStr.padLeft(paidPad > 0 ? paidPad : 1)}');
    if (balanceDue > 0) {
      gen.line('Balance Due: ${balanceStr.padLeft(balancePad > 0 ? balancePad : 1)}', bold: true);
    } else {
      gen.line('Change: ${changeStr.padLeft(changePad > 0 ? changePad : 1)}');
    }
    
    gen.line(divider, align: 1);
    
    // Explicit Disclaimer (Bottom) & Footer
    gen.line("THIS IS NOT AN OFFICIAL RECEIPT", bold: true, align: 1);
    gen.line('Thank you for your purchase!', align: 1);
    gen.feed(3);
    gen.cut();

    final bytes = Uint8List.fromList(gen.bytes);
    try {
      await _printerChannel.invokeMethod('printRaw', {
        'bytes': bytes,
        'preferredBtAddress': preferredBtAddress,
      });
    } on PlatformException catch (e) {
      throw e.message ?? e.toString();
    } catch (e) {
      throw 'An unexpected print error occurred: $e';
    }
  }
}
