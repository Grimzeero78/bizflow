import 'dart:async';
import 'dart:typed_data';
import 'dart:math';
import 'dart:io';
import 'dart:convert';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:intl/intl.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'translations.dart';
import 'app_database.dart';
import 'finance_yearly_chart.dart';
import 'models.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:camera/camera.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:path_provider/path_provider.dart';
import 'package:confetti/confetti.dart';
import 'currency_detector.dart';
import 'mpesa_parser.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:flutter_tts/flutter_tts.dart';

final GlobalKey<_MainScreenState> _mainScreenKey =
    GlobalKey<_MainScreenState>();

void _showPermissionSettingsMessage(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(message),
      action: SnackBarAction(
        label: 'Open Settings',
        onPressed: () async {
          final opened = await openAppSettings();
          if (!opened && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Unable to open system settings.')),
            );
          }
        },
      ),
    ),
  );
}

/// Big Play design tokens (Round 4 · design A).
class BigPlay {
  static const lime = Color(0xFF1ED760);
  static const limeDeep = Color(0xFF0FA34E);
  static const danger = Color(0xFFFF4E5E);
  static const dangerDeep = Color(0xFFD93748);
  static const teal = Color(0xFF2DD4BF);
  static const tealDeep = Color(0xFF0E9F8A);
  static const darkBg = Color(0xFF0B0E0C);
  static const darkSurface = Color(0xFF161B17);
  static const darkLine = Color(0xFF232B25);
  static const darkInk = Color(0xFFF2F5F0);
  static const darkMuted = Color(0xFF8DA295);
  static const lightBg = Color(0xFFF1F3EE);
  static const lightSurface = Color(0xFFFFFFFF);
  static const lightLine = Color(0xFFE2E8E2);
  static const lightInk = Color(0xFF0D130F);
  static const lightMuted = Color(0xFF67766C);
}

void main() async {
  WidgetsBinding widgetsBinding = WidgetsFlutterBinding.ensureInitialized();
  FlutterNativeSplash.preserve(widgetsBinding: widgetsBinding);

  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
  ));

  runApp(
    ChangeNotifierProvider(
      create: (_) => AppProvider()..loadData(),
      child: const MyApp(),
    ),
  );
}

class AppProvider extends ChangeNotifier {
  static const channel = MethodChannel('stockipa/sms');
  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();
  final StreamController<String> _goalAchievedController =
      StreamController<String>.broadcast();

  List<Transaction> _transactions = [];
  List<StockItem> _stockItems = [];
  AppSettings _settings = AppSettings();
  final List<Map<String, dynamic>> _pendingIncomingTransactions = [];
  bool _isDataLoaded = false;
  DateTime? _lastGoalsSetDate;

  DateTime _currentDay = DateTime.now();
  bool _smsPermissionGranted = false;
  bool _cameraPermissionGranted = false;
  bool _notificationPermissionGranted = false;
  bool _notificationsEnabled = true;
  Timer? _summaryNotificationTimer;
  bool get smsPermissionGranted => _smsPermissionGranted;
  bool get cameraPermissionGranted => _cameraPermissionGranted;
  bool get notificationPermissionGranted => _notificationPermissionGranted;
  bool get notificationsEnabled => _notificationsEnabled;

  double _dailySaleTarget = 0;
  double _dailyExpenseLimit = 0;
  double _dailySavingTarget = 0;
  String _goalPeriod = 'daily';
  DateTime? _customStartDate;
  DateTime? _customEndDate;
  String get goalPeriod => _goalPeriod;
  double get dailySaleTarget => _dailySaleTarget;
  double get dailyExpenseLimit => _dailyExpenseLimit;
  double get dailySavingTarget => _dailySavingTarget;

  List<Transaction> get transactions => _transactions;
  List<StockItem> get stockItems => _stockItems;
  AppSettings get settings => _settings;
  Stream<String> get goalAchievedStream => _goalAchievedController.stream;

  Map<String, String> get translations {
    final defaultMap = translationsMap['en']!;
    final localeMap = translationsMap[_settings.language];
    if (localeMap == null) return defaultMap;
    return {...defaultMap, ...localeMap};
  }

  String getCurrencySymbol() {
    const symbols = {
      'USD': '\$',
      'KSH': 'KSh',
      'EUR': '€',
      'GBP': '£',
      'SAR': 'ر.س',
      'CNY': '¥',
      'INR': '₹',
      'JPY': '¥',
    };
    return symbols[_settings.currency] ?? 'KSh';
  }

  String formatAmount(num amount) {
    try {
      final double v = amount.toDouble();
      if (v == v.toInt()) {
        return v.toInt().toString();
      }
      return NumberFormat('#,##0.##', Intl.defaultLocale).format(v);
    } catch (e) {
      return amount.toString();
    }
  }

  String formatCurrency(num amount) {
    return '${getCurrencySymbol()}${formatAmount(amount)}';
  }

  void _setupMethodChannelListener() {
    try {
      channel.setMethodCallHandler((call) async {
        if (call.method == "onTransactionCaptured") {
          final data = Map<String, dynamic>.from(call.arguments as Map);
          final added = await _handleIncomingMpesa(data, silent: true);
          if (_isDataLoaded && added) {
            await _saveData();
            notifyListeners();
            _scheduleDailySummaryNotification();
            _checkDailyGoals().ignore();
          }
          if (_isDataLoaded && data['id'] is String) {
            await channel.invokeMethod(
              'ackStoredTransactions',
              <String>[data['id'] as String],
            );
          }
        }
      });
    } catch (e) {
      debugPrint("Error setting up MethodChannel: $e");
    }
  }

  Future<void> _initLocalNotifications() async {
    try {
      const AndroidInitializationSettings androidSettings =
          AndroidInitializationSettings('ic_stat_notification');
      final DarwinInitializationSettings iosSettings =
          DarwinInitializationSettings();
      final InitializationSettings initSettings = InitializationSettings(
        android: androidSettings,
        iOS: iosSettings,
      );

      await _localNotifications.initialize(
        settings: initSettings,
        onDidReceiveNotificationResponse: (NotificationResponse response) {
          if (response.payload == 'today') {
            _mainScreenKey.currentState?.showToday();
          }
        },
      );
      final launchDetails =
          await _localNotifications.getNotificationAppLaunchDetails();
      if (launchDetails?.didNotificationLaunchApp == true &&
          launchDetails?.notificationResponse?.payload == 'today') {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _mainScreenKey.currentState?.showToday();
        });
      }
    } catch (e) {
      // Log error but don't crash the app; user just won't see notifications
      debugPrint('CRITICAL: Local notifications failed to initialize: $e');
    }
  }

  Future<bool> _ensureNotificationPermission() async {
    if (!_notificationsEnabled) return false;
    _notificationPermissionGranted = await _areNotificationsAllowed();
    return _notificationPermissionGranted;
  }

  Future<bool> _areNotificationsAllowed() async {
    if (!await Permission.notification.isGranted) return false;
    if (!Platform.isAndroid) return true;
    return await _localNotifications
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>()
            ?.areNotificationsEnabled() ??
        false;
  }

  Future<void> refreshPermissionStatuses() async {
    _smsPermissionGranted = await Permission.sms.isGranted;
    _notificationPermissionGranted = await _areNotificationsAllowed();
    if (_notificationsEnabled && !_notificationPermissionGranted) {
      _notificationsEnabled = false;
    }
    _cameraPermissionGranted = await Permission.camera.isGranted;
    notifyListeners();
  }

  void _scheduleDailySummaryNotification() {
    _summaryNotificationTimer?.cancel();
    _summaryNotificationTimer = Timer(
      const Duration(milliseconds: 800),
      () => _showDailySummaryNotification().ignore(),
    );
  }

  Future<bool> setNotificationsEnabled(bool enabled) async {
    if (enabled) {
      var status = await Permission.notification.status;
      final prefs = await SharedPreferences.getInstance();
      final alreadyRequested =
          prefs.getBool('notification_permission_requested') ?? false;
      if (!status.isGranted &&
          !alreadyRequested &&
          !status.isPermanentlyDenied &&
          !status.isRestricted) {
        if (Platform.isAndroid) {
          final androidNotifications =
              _localNotifications.resolvePlatformSpecificImplementation<
                  AndroidFlutterLocalNotificationsPlugin>();
          final granted =
              await androidNotifications?.requestNotificationsPermission() ??
                  false;
          status = granted ? PermissionStatus.granted : PermissionStatus.denied;
        } else {
          status = await Permission.notification.request();
        }
        await prefs.setBool('notification_permission_requested', true);
      }
      _notificationPermissionGranted =
          status.isGranted && await _areNotificationsAllowed();
      _notificationsEnabled = _notificationPermissionGranted;
    } else {
      _notificationsEnabled = false;
      await _localNotifications.cancel(id: 9999);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(
        'daily_summary_notifications_enabled', _notificationsEnabled);
    if (Platform.isAndroid) {
      await channel.invokeMethod(
        'setNotificationsEnabled',
        _notificationsEnabled,
      );
    }
    notifyListeners();
    if (_notificationsEnabled) {
      await _showNotificationTest();
    }
    return _notificationsEnabled;
  }

  Future<void> _showNotificationTest() async {
    try {
      if (!await _ensureNotificationPermission()) return;
      await _localNotifications.show(
        id: 9998,
        title: 'BizFlow notifications are on',
        body: 'Transaction and goal alerts can now reach this device.',
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            'bizflow_notification_test_v1',
            'Notification test',
            channelDescription:
                'Confirms that BizFlow notifications are enabled',
            icon: 'ic_stat_notification',
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
          ),
          iOS: DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
            presentBanner: true,
          ),
        ),
      );
    } catch (error, stackTrace) {
      debugPrint('Could not send notification test: $error\n$stackTrace');
      rethrow;
    }
  }

  Future<void> _checkStockMovement(StockItem item) async {
    try {
      // Only check movement for countable items
      if (item.mode != 'countable') return;

      final now = DateTime.now();
      final sevenDaysAgo = now.subtract(const Duration(days: 7));

      // Get sales for this item
      final itemSales = _transactions
          .where((t) => t.stockItemId == item.id && t.type == 'sale')
          .toList();

      final recentSalesCount =
          itemSales.where((t) => t.date.isAfter(sevenDaysAgo)).length;
      final totalSold = itemSales.length;

      // Calculate Item Age
      final itemAgeDays = now.difference(item.dateAdded).inDays;

      final initialQty = item.initialQuantity > 0
          ? item.initialQuantity
          : (item.quantity + totalSold);

      // Leverage Logic:
      // 1. Fast Moving: Sold > 30% of initial stock in the last 7 days
      final t = translations;
      if (initialQty > 0 && (recentSalesCount / initialQty) >= 0.3) {
        final String fastTitle =
            t['notification_fast_moving_stock_title'] ?? 'Fast Moving Stock';
        final String fastBody = (t['notification_fast_moving_stock_body'] ??
                '{itemName} is selling fast! {count} sold this week.')
            .replaceAll('{itemName}', item.name)
            .replaceAll('{count}', recentSalesCount.toString());
        await _showMovementNotification(
          id: (item.id.hashCode + 1).remainder(100000),
          title: fastTitle,
          body: fastBody,
          channelId: 'stock_fast_move',
        );
        return; // Prioritize fast moving alert
      }

      // 2. Slow Moving: Item is > 14 days old and sold < 5% of initial stock
      if (itemAgeDays >= 14 &&
          initialQty > 0 &&
          (totalSold / initialQty) < 0.05) {
        final String slowTitle =
            t['notification_slow_moving_stock_title'] ?? 'Slow Moving Stock';
        final String slowBody = (t['notification_slow_moving_stock_body'] ??
                '{itemName} hasn\'t moved much in 2 weeks. Consider a promotion.')
            .replaceAll('{itemName}', item.name);
        await _showMovementNotification(
          id: (item.id.hashCode + 2).remainder(100000),
          title: slowTitle,
          body: slowBody,
          channelId: 'stock_slow_move',
        );
      }
    } catch (e) {
      debugPrint('Movement check failed: $e');
    }
  }

  Future<void> _showMovementNotification({
    required int id,
    required String title,
    required String body,
    required String channelId,
  }) async {
    if (!await _ensureNotificationPermission()) return;

    final androidDetails = AndroidNotificationDetails(
      '${channelId}_v5',
      'Inventory Insights',
      channelDescription: 'Alerts for fast or slow moving inventory',
      icon: 'ic_stat_notification',
      importance: Importance.max,
      priority: Priority.max,
      color: channelId.contains('fast') ? Colors.orange : const Color(0xFF0FA34E),
      playSound: true,
      enableLights: true,
      styleInformation: BigTextStyleInformation(body),
    );

    const iosDetails = DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
        presentBanner: true);
    final details =
        NotificationDetails(android: androidDetails, iOS: iosDetails);
    await _localNotifications.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: details,
    );
  }

  Future<void> _checkProfitGoalReached(StockItem item) async {
    try {
      if (!await _ensureNotificationPermission()) return;
      final t = translations;
      final symbol = getCurrencySymbol();

      // Calculate total actual sales for this specific item
      final double actualSales = _transactions
          .where((tx) => tx.stockItemId == item.id && tx.type == 'sale')
          .fold(0.0, (sum, tx) => sum + tx.amount);

      double target = 0.0;
      if (item.mode == 'countable') {
        // For countable, the target is the total value of initial stock at selling price
        target = item.initialQuantity * item.sellingPrice;
      } else {
        target = item.expectedTotalSales ?? 0.0;
      }

      if (target > 0 && actualSales >= target) {
        final int id = (item.id.hashCode + 3).remainder(100000);
        final String title = '${t['goalReached']}';
        final String body =
            '${t['profitGoalDesc']} ${item.name}! ${t['total']}: $symbol${formatAmount(actualSales)}';

        final androidDetails = AndroidNotificationDetails(
          'stockipa_goals_v5',
          'Milestones & Achievements',
          channelDescription: 'Alerts when sales targets are reached',
          icon: 'ic_stat_notification',
          importance: Importance.max,
          priority: Priority.max,
          enableLights: true,
          playSound: true,
          color: Colors.amber,
          styleInformation: BigTextStyleInformation(body),
        );
        const iosDetails = DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
            presentBanner: true);
        final details =
            NotificationDetails(android: androidDetails, iOS: iosDetails);
        await _localNotifications.show(
          id: id,
          title: title,
          body: body,
          notificationDetails: details,
        );
      }
    } catch (e) {
      debugPrint('Error checking profit goal: $e');
    }
  }

  Future<void> _showDailySummaryNotification() async {
    try {
      if (!await _ensureNotificationPermission()) return;

      final today = DateTime.now();
      final dayTransactions = _transactions.where((transaction) =>
          transaction.date.year == today.year &&
          transaction.date.month == today.month &&
          transaction.date.day == today.day);
      final income = dayTransactions
          .where((tx) => tx.type == 'sale')
          .fold(0.0, (sum, tx) => sum + tx.amount);
      final expenses = dayTransactions
          .where((tx) => tx.type == 'expense')
          .fold(0.0, (sum, tx) => sum + tx.amount);
      final net = income - expenses;
      final body =
          "Income: ${formatCurrency(income)} | Expenses: ${formatCurrency(expenses)} | Net: ${formatCurrency(net)}";
      final details = NotificationDetails(
        android: AndroidNotificationDetails(
          'daily_mpesa_summary_v2',
          'Daily M-Pesa Summary',
          channelDescription:
              'One updated summary of today’s income and expenses',
          icon: 'ic_stat_notification',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          styleInformation: BigTextStyleInformation(body),
        ),
        iOS: const DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: true,
          presentBanner: true,
        ),
      );
      await _localNotifications.show(
        id: 9999,
        title: "Today's M-Pesa Summary",
        body: body,
        notificationDetails: details,
        payload: 'today',
      );
    } catch (e) {
      debugPrint('Error updating daily summary notification: $e');
    }
  }

  Future<void> _checkAndNotifyLowStock(StockItem item) async {
    try {
      if (item.mode != 'countable') return;
      if (!await _ensureNotificationPermission()) return;

      final int initial =
          item.initialQuantity > 0 ? item.initialQuantity : item.quantity;
      // Use custom limit if set, otherwise fallback to 30% of initial
      final int threshold = item.lowStockLimit ?? (initial * 0.3).ceil();

      if (threshold > 0 && item.quantity <= threshold) {
        final int id = DateTime.now().millisecondsSinceEpoch.remainder(100000);
        final t = translations;
        final String title =
            t['notification_low_stock_title'] ?? 'Low Stock Alert!';
        final double remainingPercent =
            initial > 0 ? ((item.quantity / initial) * 100) : 0;
        final String body = (t['notification_low_stock_body'] ??
                '{itemName} is low: {quantity} left ({percent}%)')
            .replaceAll('{itemName}', item.name)
            .replaceAll('{quantity}', item.quantity.toString())
            .replaceAll('{percent}', remainingPercent.toStringAsFixed(0));

        final androidDetails = AndroidNotificationDetails(
          'stockipa_low_stock_v5',
          'Low Stock',
          channelDescription: 'Alerts when stock reaches low threshold',
          icon: 'ic_stat_notification',
          importance: Importance.max,
          priority: Priority.max,
          color: Colors.orange,
          playSound: true,
          styleInformation: BigTextStyleInformation(body),
        );
        const iosDetails = DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
            presentBanner: true);
        final details =
            NotificationDetails(android: androidDetails, iOS: iosDetails);

        await _localNotifications.show(
          id: id,
          title: title,
          body: body,
          notificationDetails: details,
        );
      }
    } catch (e) {
      debugPrint('Error showing low-stock notification: $e');
    }
  }

  /// Processes incoming M-PESA data.
  /// Returns true if a new transaction was actually added.
  Future<bool> _handleIncomingMpesa(Map<String, dynamic> data,
      {bool silent = false}) async {
    try {
      if (data['type'] == null && data['message'] is String) {
        final parsed = MpesaMessageParser.parse(
          data['message'] as String,
          receivedAtMilliseconds: data['timestamp'] as int?,
        );
        if (parsed == null) return false;
        data = parsed.toMap();
      }
      if (!_isDataLoaded) {
        _pendingIncomingTransactions.add(data);
        return true;
      }

      final String rawType = data['type'] as String? ?? 'expense';
      final String? rawCategory = data['category'] as String?;
      // Business receive-money notifications (Jumbe) and disbursed loans
      // are money IN, not invisible "transfers".
      final bool moneyInTransfer = (rawType == 'transfer' || rawType == 'business_transfer') &&
          (rawCategory == 'jumbe_notification' ||
              rawCategory == 'loan_disbursement');
      // Map incoming categories to appropriate core types
      final String type = (rawType == 'sale' ||
              rawType == 'income' ||
              moneyInTransfer)
          ? 'sale'
          : (rawType == 'bank_saving' || rawType == 'savings'
              ? 'savings'
              : (rawType == 'transfer' || rawType == 'business_transfer'
                  ? 'transfer'
                  : 'expense'));
      final String? category = data['category'] as String?;
      final String? sourceTransactionId = data['transactionId'] as String?;
      final double amount = (data['amount'] as num?)?.toDouble() ?? 0.0;
      final String party = data['party'] as String? ?? 'Unknown';
      final String message = data['message'] as String? ?? '';
      final int timestamp =
          data['timestamp'] as int? ?? DateTime.now().millisecondsSinceEpoch;
      final double? balance = (data['balance'] as num?)?.toDouble();
      final double? fee = (data['fee'] as num?)?.toDouble();
      final double? fulizaBalance = (data['fulizaBalance'] as num?)?.toDouble();
      final String? counterpartyPhone = data['counterpartyPhone'] as String?;
      final String? counterpartyName =
          data['counterpartyName'] as String? ?? data['party'] as String?;
      final String? jumbeId = data['jumbeId'] as String?;

      // Efficient lookup
      final bool exists = _transactions.any((t) {
        if (sourceTransactionId != null) {
          return t.sourceTransactionId == sourceTransactionId ||
              t.id == sourceTransactionId;
        }
        return t.date.millisecondsSinceEpoch == timestamp &&
            t.amount == amount &&
            t.type == type;
      });

      if (!exists && amount > 0) {
        final transaction = Transaction(
          id: '${timestamp}_${Random().nextInt(999)}',
          type: type,
          amount: amount,
          quantity: 1,
          description: message.isNotEmpty ? message : party,
          date: DateTime.fromMillisecondsSinceEpoch(timestamp),
          balance: balance,
          fee: fee,
          fulizaBalance: fulizaBalance,
          category: category,
          sourceTransactionId: sourceTransactionId,
          counterpartyName: counterpartyName,
          counterpartyPhone: counterpartyPhone,
          jumbeId: jumbeId,
        );

        _transactions.insert(0, transaction);

        if (!silent) {
          await _saveData();
          notifyListeners();
          _checkDailyGoals().ignore();
        }
        return true;
      }
      return false;
    } catch (e) {
      debugPrint("Error handling incoming M-PESA: $e");
      return false;
    }
  }

  Future<void> syncMpesaTransactions() async {
    try {
      if (!Platform.isAndroid) return;
      _smsPermissionGranted = await Permission.sms.isGranted;
      if (!_smsPermissionGranted) return;

      final List<dynamic>? list =
          await channel.invokeMethod('getStoredTransactions');
      if (list != null) {
        bool needsSave = false;
        final acknowledgedIds = <String>[];
        for (var item in list) {
          final data = Map<String, dynamic>.from(item as Map);
          if (data['id'] is String) acknowledgedIds.add(data['id'] as String);
          if (await _handleIncomingMpesa(data, silent: true)) {
            needsSave = true;
          }
        }
        if (needsSave) {
          await _saveData();
          notifyListeners();
          _scheduleDailySummaryNotification();
          _checkDailyGoals().ignore();
        }
        if (acknowledgedIds.isNotEmpty) {
          await channel.invokeMethod('ackStoredTransactions', acknowledgedIds);
        }
      }
    } catch (e, st) {
      debugPrint("Error syncing M-PESA: $e\n$st");
    }
  }

  Future<void> _loadFromDatabase() async {
    final db = await AppDatabase.instance;
    _transactions = await db.loadTransactions();
    _transactions.sort((a, b) => b.date.compareTo(a.date));

    _stockItems = await db.loadStockItems();
    _stockItems.sort((a, b) => b.dateAdded.compareTo(a.dateAdded));

    _settings = await db.loadSettings();
  }

  Future<void> loadData() async {
    try {
      _setupMethodChannelListener();
      await _loadFromDatabase();

      _isDataLoaded = true;
      await _saveData();

      try {
        Intl.defaultLocale = _settings.language;
        await initializeDateFormatting(_settings.language);
      } catch (e, st) {
        debugPrint("Error initializing locale: $e");
        debugPrint(st.toString());
      }

      // Process any transactions that arrived while the database was loading
      if (_pendingIncomingTransactions.isNotEmpty) {
        for (var data in _pendingIncomingTransactions) {
          await _handleIncomingMpesa(data, silent: true);
        }
        _pendingIncomingTransactions.clear();
        await _saveData();
      }

      await _initLocalNotifications();
      final prefs = await SharedPreferences.getInstance();
      _notificationPermissionGranted = await Permission.notification.isGranted;
      _notificationsEnabled =
          prefs.getBool('daily_summary_notifications_enabled') ?? true;
      _notificationPermissionGranted = await _areNotificationsAllowed();
      _notificationsEnabled =
          _notificationsEnabled && _notificationPermissionGranted;
      if (Platform.isAndroid) {
        await channel.invokeMethod(
          'setNotificationsEnabled',
          _notificationsEnabled,
        );
      }
      _smsPermissionGranted = await Permission.sms.isGranted;
      _cameraPermissionGranted = await Permission.camera.isGranted;
      await _loadDailyGoals();
      notifyListeners();
    } catch (e, st) {
      debugPrint("CRITICAL: Failed to load app data: $e\n$st");
    }
    await syncMpesaTransactions();
    FlutterNativeSplash.remove();
  }

  Future<void> checkGoalsReset() async {
    final now = DateTime.now();
    // Check if the calendar day has changed
    if (now.day != _currentDay.day ||
        now.month != _currentDay.month ||
        now.year != _currentDay.year) {
      debugPrint("System: Midnight detected. Rolling over data...");
      _currentDay = now;
      await _loadDailyGoals(); // This will clear goals if period is daily
      notifyListeners(); // This forces Home and Tracking to refresh their date filters
    } else {
      await _loadDailyGoals();
    }
  }

  Future<void> _loadDailyGoals() async {
    final prefs = await SharedPreferences.getInstance();
    _goalPeriod = prefs.getString('goalPeriod') ?? 'daily';
    if (_goalPeriod == 'permanent') _goalPeriod = 'yearly'; // Migrate old value

    final lastSetDateStr = prefs.getString('lastGoalsSetDate') ?? '';
    final now = DateTime.now();

    bool shouldReset = false;
    if (lastSetDateStr.isNotEmpty) {
      final lastDate = DateTime.parse(lastSetDateStr);
      if (_goalPeriod == 'daily') {
        shouldReset = lastDate.day != now.day ||
            lastDate.month != now.month ||
            lastDate.year != now.year;
      } else if (_goalPeriod == 'weekly') {
        // Compare week numbers within the same year
        final lastWeek = DateFormat('w').format(lastDate);
        final curWeek = DateFormat('w').format(now);
        shouldReset = lastWeek != curWeek || lastDate.year != now.year;
      } else if (_goalPeriod == 'monthly') {
        shouldReset = lastDate.month != now.month || lastDate.year != now.year;
      } else if (_goalPeriod == 'yearly') {
        shouldReset = lastDate.year != now.year;
      }
    }

    if (shouldReset) {
      _dailySaleTarget = 0;
      _dailyExpenseLimit = 0;
      _dailySavingTarget = 0;
      _customStartDate = null;
      _customEndDate = null;
      _lastGoalsSetDate = null;
      await prefs.setDouble('dailySaleTarget', 0);
      await prefs.setDouble('dailyExpenseLimit', 0);
      await prefs.setDouble('dailySavingTarget', 0);
      await prefs.remove('lastGoalsSetDate');
      await prefs.remove('customStartDate');
      await prefs.remove('customEndDate');
    } else {
      _dailySaleTarget = prefs.getDouble('dailySaleTarget') ?? 0;
      _dailyExpenseLimit = prefs.getDouble('dailyExpenseLimit') ?? 0;
      _dailySavingTarget = prefs.getDouble('dailySavingTarget') ?? 0;
      final startStr = prefs.getString('customStartDate');
      final endStr = prefs.getString('customEndDate');
      if (startStr != null) _customStartDate = DateTime.parse(startStr);
      if (endStr != null) _customEndDate = DateTime.parse(endStr);
      if (lastSetDateStr.isNotEmpty) {
        _lastGoalsSetDate = DateTime.parse(lastSetDateStr);
      }
    }
  }

  Future<void> _syncGoalsToNative() async {
    try {
      final now = DateTime.now();
      final nowMs = now.millisecondsSinceEpoch;

      // Calculate End Date based on period
      DateTime end;
      if (_goalPeriod == 'daily') {
        end = DateTime(now.year, now.month, now.day, 23, 59, 59);
      } else if (_goalPeriod == 'weekly') {
        end = now.add(Duration(days: 7 - now.weekday));
      } else if (_goalPeriod == 'monthly') {
        end = DateTime(now.year, now.month + 1, 0);
      } else if (_goalPeriod == 'yearly') {
        end = DateTime(now.year, 12, 31);
      } else {
        end = _customEndDate ?? now.add(const Duration(days: 30));
      }

      final List<Map<String, dynamic>> goals = [
        if (_dailySaleTarget > 0)
          {
            'id': 'sale_target',
            'title': 'Sale Target',
            'type': 'sale',
            'targetAmount': _dailySaleTarget,
            'startDate': nowMs,
            'endDate': end.millisecondsSinceEpoch
          },
        if (_dailyExpenseLimit > 0)
          {
            'id': 'expense_limit',
            'title': 'Expense Limit',
            'type': 'expense',
            'targetAmount': _dailyExpenseLimit,
            'startDate': nowMs,
            'endDate': end.millisecondsSinceEpoch
          },
        if (_dailySavingTarget > 0)
          {
            'id': 'saving_goal',
            'title': 'Saving Goal',
            'type': 'savings',
            'targetAmount': _dailySavingTarget,
            'startDate': nowMs,
            'endDate': end.millisecondsSinceEpoch
          },
      ];

      for (var goalData in goals) {
        await AppProvider.channel
            .invokeMethod('setGoal', {'goal': jsonEncode(goalData)});
      }
    } catch (e) {
      debugPrint('Failed to sync goals to native: $e');
    }
  }

  Future<void> updateDailyGoals({
    double? sale,
    double? expense,
    double? saving,
    String? period,
    DateTime? customStart,
    DateTime? customEnd,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final t = translations;

    await prefs.reload();

    // Reset notification locks so user is alerted if new goals are already met
    await prefs.remove('notified_sale_goal');
    await prefs.remove('notified_expense_goal');
    await prefs.remove('notified_saving_goal');

    if (sale != null) {
      _dailySaleTarget = sale;
      await prefs.setDouble('dailySaleTarget', sale);
    }
    if (expense != null) {
      _dailyExpenseLimit = expense;
      await prefs.setDouble('dailyExpenseLimit', expense);
    }
    if (saving != null) {
      _dailySavingTarget = saving;
      await prefs.setDouble('dailySavingTarget', saving);
    }
    if (period != null) {
      _goalPeriod = period;
      await prefs.setString('goalPeriod', period);
    }
    if (customStart != null) {
      _customStartDate = customStart;
      await prefs.setString('customStartDate', customStart.toIso8601String());
    }
    if (customEnd != null) {
      _customEndDate = customEnd;
      await prefs.setString('customEndDate', customEnd.toIso8601String());
    }

    final now = DateTime.now();
    _lastGoalsSetDate = now;
    await prefs.setString('lastGoalsSetDate', now.toIso8601String());

    final List<String> summary = [];
    if (_dailySaleTarget > 0) {
      summary
          .add('${t['sale'] ?? 'Sale'}: ${formatCurrency(_dailySaleTarget)}');
    }
    if (_dailyExpenseLimit > 0) {
      summary.add(
          '${t['expenseLimit'] ?? 'Limit'}: ${formatCurrency(_dailyExpenseLimit)}');
    }
    if (_dailySavingTarget > 0) {
      summary.add(
          '${t['savings'] ?? 'Saving'}: ${formatCurrency(_dailySavingTarget)}');
    }

    final String periodLabel = t[_goalPeriod] ?? _goalPeriod;
    final String body = summary.isEmpty
        ? (t['notification_goals_reset_body'] ?? 'All targets reset')
        : (t['notification_goals_active_body'] ??
                'Targets for {period}: {summary}')
            .replaceAll('{period}', periodLabel)
            .replaceAll('{summary}', summary.join(", "));

    await _showGoalNotification(
        t['notification_goals_active_title'] ?? '🎯 Goals Active',
        body,
        'goals_updated');
    await _syncGoalsToNative();
    await _checkDailyGoals();
    notifyListeners();
  }

  Map<String, double> getGoalPeriodTotals() {
    final today = DateTime.now();
    List<Transaction> periodTxs;

    // We only want transactions from the day the goals were set forward,
    // within the current period.
    final DateTime? effectiveSetDate = _lastGoalsSetDate;

    if (_goalPeriod == 'daily') {
      final periodStart = DateTime(today.year, today.month, today.day);
      final periodEnd =
          DateTime(today.year, today.month, today.day, 23, 59, 59);
      final actualStart =
          (effectiveSetDate != null && effectiveSetDate.isAfter(periodStart))
              ? effectiveSetDate
              : periodStart;

      periodTxs = _transactions
          .where((t) =>
              (t.date.isAtSameMomentAs(actualStart) ||
                  t.date.isAfter(actualStart)) &&
              t.date.isBefore(periodEnd.add(const Duration(seconds: 1))))
          .toList();
    } else if (_goalPeriod == 'weekly') {
      final weekStart = DateTime(today.year, today.month, today.day)
          .subtract(Duration(days: today.weekday - 1));
      final weekEnd = weekStart.add(const Duration(days: 7));

      final actualStart =
          (effectiveSetDate != null && effectiveSetDate.isAfter(weekStart))
              ? effectiveSetDate
              : weekStart;

      periodTxs = _transactions
          .where((t) =>
              (t.date.isAtSameMomentAs(actualStart) ||
                  t.date.isAfter(actualStart)) &&
              t.date.isBefore(weekEnd))
          .toList();
    } else if (_goalPeriod == 'monthly') {
      final monthStart = DateTime(today.year, today.month, 1);
      final monthEnd = DateTime(today.year, today.month + 1, 1);

      final actualStart =
          (effectiveSetDate != null && effectiveSetDate.isAfter(monthStart))
              ? effectiveSetDate
              : monthStart;

      periodTxs = _transactions
          .where((t) =>
              (t.date.isAtSameMomentAs(actualStart) ||
                  t.date.isAfter(actualStart)) &&
              t.date.isBefore(monthEnd))
          .toList();
    } else if (_goalPeriod == 'yearly') {
      final yearStart = DateTime(today.year, 1, 1);
      final yearEnd = DateTime(today.year + 1, 1, 1);

      final actualStart =
          (effectiveSetDate != null && effectiveSetDate.isAfter(yearStart))
              ? effectiveSetDate
              : yearStart;

      periodTxs = _transactions
          .where((t) =>
              (t.date.isAtSameMomentAs(actualStart) ||
                  t.date.isAfter(actualStart)) &&
              t.date.isBefore(yearEnd))
          .toList();
    } else if (_goalPeriod == 'custom' &&
        _customStartDate != null &&
        _customEndDate != null) {
      final start = DateTime(_customStartDate!.year, _customStartDate!.month,
          _customStartDate!.day);
      final end = DateTime(_customEndDate!.year, _customEndDate!.month,
          _customEndDate!.day, 23, 59, 59);

      // Ensure custom goals also respect the "start fresh" rule if the start date is today
      final actualStart =
          (effectiveSetDate != null && effectiveSetDate.isAfter(start))
              ? effectiveSetDate
              : start;

      periodTxs = _transactions
          .where((t) =>
              (t.date.isAtSameMomentAs(actualStart) ||
                  t.date.isAfter(actualStart)) &&
              t.date.isBefore(end.add(const Duration(seconds: 1))))
          .toList();
    } else {
      periodTxs = _transactions;
    }

    return {
      'sales': periodTxs
          .where((t) => t.type == 'sale')
          .fold(0.0, (sum, t) => sum + t.amount),
      'expenses': periodTxs
          .where((t) => t.type == 'expense')
          .fold(0.0, (sum, t) => sum + t.amount),
      'savings': periodTxs
          .where((t) => t.type == 'savings')
          .fold(0.0, (sum, t) => sum + t.amount),
    };
  }

  Future<void> _checkDailyGoals() async {
    final prefs = await SharedPreferences.getInstance();
    final t = translations;
    await prefs.reload();

    final today = DateTime.now();
    final totals = getGoalPeriodTotals();
    final sales = totals['sales']!;
    final expenses = totals['expenses']!;
    final savings = totals['savings']!;

    String periodToken;
    if (_goalPeriod == 'daily') {
      periodToken = DateFormat('yyyy-MM-dd').format(today);
    } else if (_goalPeriod == 'weekly') {
      periodToken = DateFormat('yyyy-w').format(today);
    } else if (_goalPeriod == 'monthly') {
      periodToken = DateFormat('yyyy-MM').format(today);
    } else if (_goalPeriod == 'yearly') {
      periodToken = DateFormat('yyyy').format(today);
    } else {
      periodToken = 'custom';
    }

    // Check if already notified for this specific period instance
    final notifiedSale = prefs.getString('notified_sale_goal') == periodToken;
    final notifiedExpense =
        prefs.getString('notified_expense_goal') == periodToken;
    final notifiedSaving =
        prefs.getString('notified_saving_goal') == periodToken;

    final String periodLabel = t[_goalPeriod] ??
        '${_goalPeriod[0].toUpperCase()}${_goalPeriod.substring(1)}';

    if (_dailySaleTarget > 0 && sales >= _dailySaleTarget && !notifiedSale) {
      await prefs.setString('notified_sale_goal', periodToken);
      _goalAchievedController.add('sale');
      final String title = (t['notification_sale_target_title'] ??
              '{period} Sale Target Reached!')
          .replaceAll('{period}', periodLabel);
      final String body = (t['notification_sale_target_body'] ??
              'Amazing! You reached your target of {target}. Total: {total}')
          .replaceAll('{target}', formatCurrency(_dailySaleTarget))
          .replaceAll('{total}', formatCurrency(sales));
      _showGoalNotification(title, body, 'sale_target');
    }

    // Changed condition from > to >= as requested
    if (_dailyExpenseLimit > 0 &&
        expenses >= _dailyExpenseLimit &&
        !notifiedExpense) {
      await prefs.setString('notified_expense_goal', periodToken);
      _goalAchievedController.add('expense');
      final String title = (t['notification_expense_limit_title'] ??
              '{period} Expense Limit Exceeded!')
          .replaceAll('{period}', periodLabel);
      final String body = (t['notification_expense_limit_body'] ??
              'Watch out! You spent {amount}, which is over your limit of {limit}')
          .replaceAll('{amount}', formatCurrency(expenses))
          .replaceAll('{limit}', formatCurrency(_dailyExpenseLimit));
      _showGoalNotification(title, body, 'expense_limit');
    }

    if (_dailySavingTarget > 0 &&
        savings >= _dailySavingTarget &&
        !notifiedSaving) {
      await prefs.setString('notified_saving_goal', periodToken);
      final String title =
          (t['notification_saving_target_title'] ?? '{period} Saving Goal Met!')
              .replaceAll('{period}', periodLabel);
      final String body = (t['notification_saving_target_body'] ??
              'Great job! You saved {saved}. Goal was {target}')
          .replaceAll('{saved}', formatCurrency(savings))
          .replaceAll('{target}', formatCurrency(_dailySavingTarget));
      _goalAchievedController.add('saving');
      _showGoalNotification(title, body, 'saving_target');
    }
  }

  Future<void> _showGoalNotification(
      String title, String body, String channelId) async {
    if (!await _ensureNotificationPermission()) return;

    try {
      // Define distinct sounds and vibration patterns based on the goal type
      Int64List? vibrationPattern;
      AndroidNotificationSound? androidSound;
      String? iosSound;

      if (channelId == 'expense_limit') {
        vibrationPattern = Int64List.fromList(
            [0, 400, 200, 400, 200, 400, 200, 400]); // Aggressive Alarm
        androidSound =
            const RawResourceAndroidNotificationSound('expense_alert');
        iosSound = 'expense_alert.aiff';
      } else if (channelId == 'sale_target' || channelId == 'saving_target') {
        vibrationPattern =
            Int64List.fromList([0, 200, 100, 200]); // "Success" double-tap
        androidSound =
            const RawResourceAndroidNotificationSound('goal_success');
        iosSound = 'goal_success.aiff';
      } else {
        vibrationPattern =
            Int64List.fromList([0, 100]); // Subtle single tap for updates
      }

      final bool isExpenseAlert = channelId == 'expense_limit';

      final androidDetails = AndroidNotificationDetails(
        'daily_goals_${channelId}_v10', // Incremented to v10 to force the OS to refresh sound/vibration
        isExpenseAlert
            ? 'Daily Expense Alerts - URGENT'
            : 'Daily Goal Achievements', // Human-readable channel name
        channelDescription: isExpenseAlert
            ? 'Urgent alarm alerts for expense limit exceeded'
            : 'Catchy alerts for daily business targets',
        icon: 'ic_stat_notification',
        importance: Importance.max,
        priority: Priority.max,
        audioAttributesUsage: isExpenseAlert
            ? AudioAttributesUsage.alarm
            : AudioAttributesUsage.notification,
        category: isExpenseAlert
            ? AndroidNotificationCategory.alarm
            : AndroidNotificationCategory.promo,
        color: isExpenseAlert ? Colors.red : Colors.green,
        playSound: true,
        sound: androidSound,
        enableVibration: true,
        vibrationPattern: vibrationPattern,
        enableLights: true,
        ledColor: isExpenseAlert ? Colors.red : Colors.green,
        ledOnMs: isExpenseAlert ? 500 : 1000,
        ledOffMs: isExpenseAlert ? 300 : 500,
        styleInformation: BigTextStyleInformation(body),
        fullScreenIntent: isExpenseAlert ? true : false,
      );

      final iosDetails = DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
        presentBanner: true,
        sound: iosSound,
        interruptionLevel: isExpenseAlert
            ? InterruptionLevel.critical
            : InterruptionLevel.timeSensitive,
      );

      int notificationId;
      switch (channelId) {
        case 'sale_target':
          notificationId = 1001;
          break;
        case 'expense_limit':
          notificationId = 1002;
          break;
        case 'saving_target':
          notificationId = 1003;
          break;
        case 'goals_updated':
          notificationId = 1004;
          break;
        default:
          notificationId =
              DateTime.now().millisecondsSinceEpoch.remainder(100000);
      }

      await _localNotifications.show(
        id: notificationId,
        title: title,
        body: body,
        notificationDetails:
            NotificationDetails(android: androidDetails, iOS: iosDetails),
      );
    } catch (e) {
      debugPrint('Error showing goal notification: $e');
    }
  }

  Future<void> _saveData() async {
    try {
      final db = await AppDatabase.instance;
      await db.saveAll(
        transactions: _transactions,
        stockItems: _stockItems,
        settings: _settings,
      );
    } catch (e, st) {
      debugPrint('ERROR: Data save failed! $e');
      debugPrint(st.toString());
      rethrow;
    }
  }

  Future<void> addTransaction({
    required String type,
    required double amount,
    int quantity = 1,
    required String description,
    String? stockItemId,
    String? sourceTransactionId,
    DateTime? customDate,
    String? scannedImagePath,
    String? cashNote,
  }) async {
    try {
      final nowTs = DateTime.now().millisecondsSinceEpoch;
      final transaction = Transaction(
        id: '${nowTs}_${Random().nextInt(999)}',
        type: type,
        amount: amount,
        quantity: quantity,
        description: cashNote?.trim().isNotEmpty == true
            ? cashNote!.trim()
            : description,
        stockItemId: stockItemId,
        sourceTransactionId: sourceTransactionId,
        date: customDate ?? DateTime.now(),
        imagePath: scannedImagePath,
      );

      _transactions.insert(0, transaction);

      StockItem? updatedStockItem;
      if (stockItemId != null) {
        final index = _stockItems.indexWhere((item) => item.id == stockItemId);
        if (index != -1) {
          final item = _stockItems[index];

          // Only reduce quantity for countable items. Savings don't usually affect inventory count.
          int newQty = item.quantity;
          if (item.mode == 'countable' && type != 'savings') {
            newQty = (type == 'sale'
                    ? item.quantity - quantity
                    : item.quantity + quantity)
                .clamp(0, 999999);
          }

          _stockItems[index] = _recreateStockItem(item, quantity: newQty);
          updatedStockItem = _stockItems[index];
        }
      }
      await _saveData();
      if (scannedImagePath != null) {
        final db = await AppDatabase.instance;
        await db.saveCashScan(
          amount: amount,
          note: cashNote ?? description,
          imagePath: scannedImagePath,
          scannedAt: transaction.date,
        );
      }
      notifyListeners();

      _scheduleDailySummaryNotification();
      if (updatedStockItem != null) {
        _checkAndNotifyLowStock(updatedStockItem).ignore();
        _checkStockMovement(updatedStockItem).ignore();
        _checkProfitGoalReached(updatedStockItem).ignore();
      }
      _checkDailyGoals().ignore();
    } catch (e, st) {
      debugPrint('Transaction add failed: $e\n$st');
      rethrow; // Re-throw so the UI level catch block can show the SnackBar
    }
  }

  Future<void> updateTransaction({
    required String id,
    required double amount,
    required int quantity,
    required String description,
    String? type,
    String? stockItemId,
    String? sourceTransactionId,
  }) async {
    try {
      final index = _transactions.indexWhere((t) => t.id == id);
      if (index != -1) {
        final old = _transactions[index];
        final newType = type ?? old.type;

        // Reverse impact of the old transaction on stock
        if (old.stockItemId != null) {
          final sIdx = _stockItems.indexWhere((s) => s.id == old.stockItemId);
          if (sIdx != -1) {
            final s = _stockItems[sIdx];
            if (s.mode == 'countable' && old.type != 'savings') {
              final revertedQty = (old.type == 'sale'
                      ? s.quantity + old.quantity
                      : s.quantity - old.quantity)
                  .clamp(0, 999999);
              _stockItems[sIdx] = _recreateStockItem(s, quantity: revertedQty);
            }
          }
        }

        // Update the transaction
        _transactions[index] = Transaction(
          id: old.id,
          type: newType,
          amount: amount,
          quantity: quantity,
          description: description,
          stockItemId: stockItemId,
          date: old.date,
          balance: old.balance,
          fee: old.fee,
          fulizaBalance: old.fulizaBalance,
          category: old.category,
          sourceTransactionId: sourceTransactionId,
          counterpartyName: old.counterpartyName,
          counterpartyPhone: old.counterpartyPhone,
          jumbeId: old.jumbeId,
          imagePath: old.imagePath,
        );

        // Apply impact of the updated transaction on stock
        if (stockItemId != null) {
          final sIdx = _stockItems.indexWhere((s) => s.id == stockItemId);
          if (sIdx != -1) {
            final s = _stockItems[sIdx];
            if (s.mode == 'countable' && newType != 'savings') {
              final newQty = (newType == 'sale'
                      ? s.quantity - quantity
                      : s.quantity + quantity)
                  .clamp(0, 999999);
              _stockItems[sIdx] = _recreateStockItem(s, quantity: newQty);
            }
          }
        }

        await _saveData();
        notifyListeners();
      }
    } catch (e, st) {
      debugPrint('ERROR: Failed to update transaction: $e');
      debugPrint(st.toString());
      rethrow;
    }
  }

  Future<void> deleteTransaction(String id) async {
    try {
      final index = _transactions.indexWhere((t) => t.id == id);
      if (index != -1) {
        final t = _transactions[index];

        // Reverse stock impact before deleting
        if (t.stockItemId != null) {
          final sIdx = _stockItems.indexWhere((s) => s.id == t.stockItemId);
          if (sIdx != -1) {
            final s = _stockItems[sIdx];
            if (s.mode == 'countable' && t.type != 'savings') {
              final restoredQty = (t.type == 'sale'
                      ? s.quantity + t.quantity
                      : s.quantity - t.quantity)
                  .clamp(0, 999999);
              _stockItems[sIdx] = _recreateStockItem(s, quantity: restoredQty);
            }
          }
        }

        _transactions.removeAt(index);
        await _saveData();
        notifyListeners();
      }
    } catch (e, st) {
      debugPrint('ERROR: Failed to delete transaction: $e');
      debugPrint(st.toString());
      rethrow;
    }
  }

  /// Helper to recreate a StockItem with modified properties
  StockItem _recreateStockItem(StockItem item, {int? quantity}) {
    return StockItem(
      id: item.id,
      name: item.name,
      quantity: quantity ?? item.quantity,
      initialQuantity: item.initialQuantity,
      buyingPrice: item.buyingPrice,
      sellingPrice: item.sellingPrice,
      mode: item.mode,
      lowStockLimit: item.lowStockLimit,
      expectedTotalSales: item.expectedTotalSales,
      totalBuyingCost: item.totalBuyingCost,
      dateAdded: item.dateAdded,
    );
  }

  Future<void> addStockItem({
    required String name,
    required int quantity,
    required double buyingPrice,
    required double sellingPrice,
    String mode = 'countable',
    int? lowStockLimit,
    double? expectedTotalSales,
    double? totalBuyingCost,
  }) async {
    try {
      final item = StockItem(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
        name: name,
        quantity: quantity,
        initialQuantity: quantity,
        buyingPrice: buyingPrice,
        sellingPrice: sellingPrice,
        mode: mode,
        lowStockLimit: lowStockLimit,
        expectedTotalSales: expectedTotalSales,
        totalBuyingCost: totalBuyingCost,
        dateAdded: DateTime.now(),
      );

      _stockItems.insert(0, item);
      await _saveData();
      notifyListeners();
    } catch (e, st) {
      debugPrint('ERROR: Failed to add stock item: $e');
      debugPrint(st.toString());
      rethrow;
    }
  }

  Future<void> updateStockItem({
    required String id,
    required String name,
    required int quantity,
    required double buyingPrice,
    required double sellingPrice,
    required String mode,
    int? lowStockLimit,
    double? expectedTotalSales,
    double? totalBuyingCost,
  }) async {
    try {
      final index = _stockItems.indexWhere((item) => item.id == id);
      if (index != -1) {
        final old = _stockItems[index];
        _stockItems[index] = StockItem(
          id: old.id,
          name: name,
          quantity: quantity,
          initialQuantity: old.initialQuantity,
          buyingPrice: buyingPrice,
          sellingPrice: sellingPrice,
          mode: mode,
          lowStockLimit: lowStockLimit,
          expectedTotalSales: expectedTotalSales,
          totalBuyingCost: totalBuyingCost,
          dateAdded: old.dateAdded,
        );
        await _saveData();
        notifyListeners();
      }
    } catch (e, st) {
      debugPrint('ERROR: Failed to update stock item: $e');
      debugPrint(st.toString());
      rethrow;
    }
  }

  Future<void> deleteStockItem(String id) async {
    try {
      _stockItems.removeWhere((item) => item.id == id);
      await _saveData();
      notifyListeners();
    } catch (e, st) {
      debugPrint('ERROR: Failed to delete stock item: $e');
      debugPrint(st.toString());
      rethrow;
    }
  }

  Future<void> updateSettings(
      {String? language, String? currency, bool? darkMode}) async {
    if (language != null) _settings.language = language;
    if (currency != null) _settings.currency = currency;
    if (darkMode != null) _settings.darkMode = darkMode;
    // update Intl locale immediately so formatting reflects language change
    try {
      Intl.defaultLocale = _settings.language;
      await initializeDateFormatting(_settings.language);
    } catch (e, st) {
      debugPrint("Error updating locale: $e");
      debugPrint(st.toString());
    }

    notifyListeners();
    await _saveData();
  }

  Future<void> clearAllData() async {
    try {
      _transactions.clear();
      _stockItems.clear();

      final db = await AppDatabase.instance;
      await db.clearAllData();

      notifyListeners();
    } catch (e, st) {
      debugPrint("Clear all data failed: $e");
      debugPrint(st.toString());
      rethrow;
    }
  }

  @override
  void dispose() {
    _summaryNotificationTimer?.cancel();
    _goalAchievedController.close();
    super.dispose();
  }
}

// ==================== MAIN APP ====================

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, _) {
        return MaterialApp(
          title: 'StocKipa',
          debugShowCheckedModeBanner: false,
          // Force the app locale to the selected language so built-in
          // date/number formatting and platform widgets follow it.
          locale: Locale(provider.settings.language),
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: languages.map((l) => Locale(l['code']!)).toList(),
          theme: ThemeData(
            fontFamily: 'Outfit',
            colorScheme: ColorScheme.fromSeed(
              seedColor: BigPlay.limeDeep,
              brightness: Brightness.light,
            ),
            scaffoldBackgroundColor: BigPlay.lightBg,
            useMaterial3: true,
          ),
          darkTheme: ThemeData(
            fontFamily: 'Outfit',
            colorScheme: ColorScheme.fromSeed(
              seedColor: BigPlay.lime,
              brightness: Brightness.dark,
            ),
            scaffoldBackgroundColor: BigPlay.darkBg,
            useMaterial3: true,
          ),
          themeMode:
              provider.settings.darkMode ? ThemeMode.dark : ThemeMode.light,
          home: MainScreen(key: _mainScreenKey),
        );
      },
    );
  }
}

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  int _currentIndex = 0;
  late final PageController _pageController;
  late ConfettiController _saleConfettiController;
  late ConfettiController _expenseConfettiController;
  late ConfettiController _savingConfettiController;
  Timer? _midnightRefreshTimer;

  void showToday() {
    if (!mounted) return;
    _pageController.jumpToPage(0);
    setState(() => _currentIndex = 0);
  }

  // Define pages as a getter or within build to ensure they refresh with the context
  List<Widget> get _pages => [
        const HomePage(),
        const TrackingPage(),
        const StockPage(),
        const SettingsPage(),
      ];

  @override
  void initState() {
    super.initState();
    _pageController = PageController(initialPage: _currentIndex);
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _checkPermissions();
    });
    _saleConfettiController =
        ConfettiController(duration: const Duration(seconds: 1));
    _expenseConfettiController =
        ConfettiController(duration: const Duration(seconds: 1));
    _savingConfettiController =
        ConfettiController(duration: const Duration(seconds: 1));

    // Listen to goal achievements for confetti effect
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Provider.of<AppProvider>(context, listen: false)
          .goalAchievedStream
          .listen((goalType) {
        if (_currentIndex == 0) {
          // Only play confetti if on Home screen
          switch (goalType) {
            case 'sale':
              _saleConfettiController.play();
              break;
            case 'expense':
              _expenseConfettiController.play();
              break;
            case 'saving':
              _savingConfettiController.play();
              break;
          }
        }
      });
    });

    // Start a timer to refresh the app state periodically (e.g., every minute)
    // This ensures daily goals and transaction lists reset at midnight even if the app stays open.
    _midnightRefreshTimer = Timer.periodic(
        const Duration(minutes: 1), (_) => _checkMidnightRefresh());
  }

  void _checkMidnightRefresh() {
    if (mounted) {
      Provider.of<AppProvider>(context, listen: false).checkGoalsReset();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pageController.dispose();
    _saleConfettiController.dispose();
    _midnightRefreshTimer?.cancel();
    _expenseConfettiController.dispose();
    _savingConfettiController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      Provider.of<AppProvider>(context, listen: false).checkGoalsReset();
      _checkPermissions();
    }
  }

  Future<void> _checkPermissions() async {
    if (!mounted) return;

    final smsGranted = await Permission.sms.isGranted;

    if (!mounted) return;
    final provider = Provider.of<AppProvider>(context, listen: false);
    await provider.refreshPermissionStatuses();

    if (smsGranted) {
      try {
        await provider.syncMpesaTransactions();
        _triggerReliabilityCheck();
      } catch (e, st) {
        debugPrint('Error syncing M-PESA after permission change: $e');
        debugPrint(st.toString());
      }
    }
  }

  Future<void> _triggerReliabilityCheck() async {
    final provider = Provider.of<AppProvider>(context, listen: false);
    final prefs = await SharedPreferences.getInstance();

    // Condition 1: User has at least one transaction (Utility proven)
    if (provider.transactions.isEmpty) return;

    // Condition 1.5: Permissions must be granted, otherwise Banner handles it
    if (!await Permission.sms.isGranted ||
        !await Permission.notification.isGranted) {
      return;
    }

    // Condition 2: Not already shown
    if (prefs.getBool('reliability_prompt_shown') ?? false) return;

    // Condition 3: Device is aggressive
    final isAggressive = await AppProvider.channel
            .invokeMethod<bool>('checkDeviceAggressiveness') ??
        false;
    if (!isAggressive) return;

    if (!mounted) return;
    _showReliabilitySheet(prefs, provider);
  }

  void _showReliabilitySheet(SharedPreferences prefs, AppProvider provider) {
    final t = provider.translations;
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (context) => Container(
        decoration: BoxDecoration(
            color: Theme.of(context).scaffoldBackgroundColor,
            borderRadius:
                const BorderRadius.vertical(top: Radius.circular(24))),
        padding: const EdgeInsets.all(24),
        child: SingleChildScrollView(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 20),
                    decoration: BoxDecoration(
                        color: Colors.grey[300],
                        borderRadius: BorderRadius.circular(2))),
                Text(
                    t['reliability_title'] ??
                        'Keep instant transaction detection active',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontSize: 20, fontWeight: FontWeight.bold)),
                const SizedBox(height: 12),
                Text(
                    t['reliability_body'] ??
                        'Some phones may pause background activity to save battery. Enable protection settings for faster and more reliable alerts.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 14, color: Colors.grey)),
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.pop(context);
                      AppProvider.channel.invokeMethod('openAutoStartSettings');
                      AppProvider.channel
                          .invokeMethod('askBatteryOptimization');
                      prefs.setBool('reliability_prompt_shown', true);
                    },
                    style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF0FA34E),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12))),
                    child:
                        Text(t['improve_reliability'] ?? 'Improve Reliability'),
                  ),
                ),
                TextButton(
                    onPressed: () {
                      Navigator.pop(context);
                      prefs.setBool('reliability_prompt_shown', true);
                    },
                    child: Text(t['maybe_later'] ?? 'Maybe Later')),
                TextButton(
                  onPressed: () {
                    Navigator.pop(context);
                    prefs.setBool('reliability_prompt_dismissed', true);
                    prefs.setBool('reliability_prompt_shown', true);
                  },
                  child: Text(
                    t['dont_show_again'] ?? "Don't show again",
                    style: TextStyle(
                        color: Theme.of(context).brightness == Brightness.dark
                            ? Colors.white38
                            : Colors.grey[600],
                        fontSize: 12),
                  ),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;

    return Scaffold(
      extendBody: true,
      body: Stack(
        children: [
          PageView(
            physics: const ClampingScrollPhysics(),
            controller: _pageController,
            onPageChanged: (index) {
              setState(() => _currentIndex = index);
            },
            children: _pages,
          ),
          Align(
            alignment: Alignment.topCenter,
            child: ConfettiWidget(
              confettiController: _saleConfettiController,
              blastDirectionality:
                  BlastDirectionality.explosive, // All directions
              shouldLoop: false, // Don't loop
              colors: const [
                Colors.green,
                Colors.yellow,
                Colors.lightGreenAccent,
              ],
              emissionFrequency: 0.05,
              numberOfParticles: 20, // number of particles to emit
              gravity: 0.3,
            ),
          ),
          Align(
            alignment: Alignment.topCenter,
            child: ConfettiWidget(
              confettiController: _expenseConfettiController,
              blastDirectionality: BlastDirectionality.explosive,
              shouldLoop: false,
              colors: const [
                Colors.red,
                Colors.orange,
                Colors.deepOrangeAccent,
              ],
              emissionFrequency: 0.05,
              numberOfParticles: 20,
              gravity: 0.3,
            ),
          ),
          Align(
            alignment: Alignment.topCenter,
            child: ConfettiWidget(
              confettiController: _savingConfettiController,
              blastDirectionality: BlastDirectionality.explosive,
              shouldLoop: false,
              colors: const [
                Color(0xFF2DD4BF),
                Color(0xFF1ED760),
                Colors.white,
              ],
              emissionFrequency: 0.05,
              numberOfParticles: 20, // number of particles to emit
              gravity: 0.3,
            ),
          ),
        ],
      ),
      floatingActionButton: _currentIndex == 0
          ? FloatingActionButton(
              onPressed: () => _showDailyGoalsForm(context),
              backgroundColor:
                  Theme.of(context).brightness == Brightness.dark
                      ? BigPlay.lime
                      : BigPlay.limeDeep,
              foregroundColor:
                  Theme.of(context).brightness == Brightness.dark
                      ? const Color(0xFF04150A)
                      : Colors.white,
              elevation: 6,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(18)),
              child: const Icon(Icons.add, size: 30),
            )
          : null,
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          color: Theme.of(context).brightness == Brightness.dark
              ? BigPlay.darkSurface
              : BigPlay.lightSurface,
          border: Border(
            top: BorderSide(
              color: Theme.of(context).brightness == Brightness.dark
                  ? BigPlay.darkLine
                  : BigPlay.lightLine,
            ),
          ),
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            child: Row(
              children: [
                _buildNavItem(
                    context, 0, Icons.home_rounded, t['home'] ?? 'Home'),
                _buildNavItem(
                    context, 1, Icons.trending_up_rounded, t['tracking'] ?? 'Tracking'),
                _buildNavItem(
                    context, 2, Icons.inventory_2_rounded, t['stock'] ?? 'Stock'),
                _buildNavItem(
                    context, 3, Icons.settings_rounded, t['settings'] ?? 'Settings'),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Big Play nav item: the active tab gets a lime-tinted pill.
  Widget _buildNavItem(
      BuildContext context, int index, IconData icon, String label) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final active = _currentIndex == index;
    final accent = isDark ? BigPlay.lime : BigPlay.limeDeep;
    final muted = isDark ? BigPlay.darkMuted : BigPlay.lightMuted;

    return Expanded(
      child: GestureDetector(
        onTap: () => _pageController.animateToPage(index,
            duration: const Duration(milliseconds: 250),
            curve: Curves.fastOutSlowIn),
        behavior: HitTestBehavior.opaque,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 3),
          padding: const EdgeInsets.symmetric(vertical: 7),
          decoration: BoxDecoration(
            color: active
                ? accent.withValues(alpha: isDark ? 0.16 : 0.12)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 22, color: active ? accent : muted),
              const SizedBox(height: 2),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: active ? FontWeight.w800 : FontWeight.w600,
                  color: active ? accent : muted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showDailyGoalsForm(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => const DailyGoalsForm(),
    );
  }
}

// ==================== HOME PAGE ====================

class HomePage extends StatelessWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;
    final largeText = MediaQuery.textScalerOf(context).scale(1) >= 1.3 ||
        MediaQuery.sizeOf(context).width < 380;

    final today = DateTime.now();
    // Robust day-only filtering for the Homepage "Fresh Start"
    final todayTransactions = provider.transactions
        .where((tx) =>
            tx.date.year == today.year &&
            tx.date.month == today.month &&
            tx.date.day == today.day)
        .toList();

    // Calculate Daily Totals for the summary cards (always resets at midnight)
    final dailySales = todayTransactions
        .where((tx) => tx.type == 'sale')
        .fold(0.0, (sum, tx) => sum + tx.amount);
    final dailyExpenses = todayTransactions
        .where((tx) => tx.type == 'expense')
        .fold(0.0, (sum, tx) => sum + tx.amount);
    final dailySavings = todayTransactions
        .where((tx) => tx.type == 'savings')
        .fold(0.0, (sum, tx) => sum + tx.amount);

    // Latest auto-detected M-PESA transaction today (for the toast card).
    final mpesaToday = todayTransactions
        .where((tx) => tx.sourceTransactionId != null)
        .toList()
      ..sort((a, b) => b.date.compareTo(a.date));
    final mpesaTx = mpesaToday.isNotEmpty ? mpesaToday.first : null;

    // Consecutive active days (ending today or yesterday).
    final streak = _computeStreak(provider.transactions);

    return Container(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SafeArea(
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 100),
          children: [
            if (Platform.isAndroid && !provider.smsPermissionGranted)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: MaterialBanner(
                  content: Text(t['permissionRationale'] ??
                      'SMS access lets StocKipa detect incoming M-PESA transactions.'),
                  actions: [
                    TextButton(
                      onPressed: () => _enableMpesaImport(context),
                      child:
                          Text(t['enableSmsImport'] ?? 'Enable M-PESA import'),
                    ),
                  ],
                ),
              ),
            Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Image.asset(
                    'assets/icon.png',
                    height: 38,
                    width: 38,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const Icon(
                        Icons.account_balance_wallet,
                        size: 38,
                        color: const Color(0xFF0FA34E)),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t['appName'] ?? 'StocKipa',
                        style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.4,
                            color: Theme.of(context).brightness ==
                                    Brightness.dark
                                ? BigPlay.darkInk
                                : BigPlay.lightInk),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        t['karibuBoss'] ?? 'Karibu, Boss 👋',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color:
                              Theme.of(context).brightness == Brightness.dark
                                  ? BigPlay.darkMuted
                                  : BigPlay.lightMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                if (streak > 0)
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: (Theme.of(context).brightness == Brightness.dark
                              ? BigPlay.lime
                              : BigPlay.limeDeep)
                          .withValues(
                              alpha:
                                  Theme.of(context).brightness ==
                                          Brightness.dark
                                      ? 0.16
                                      : 0.12),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '🔥 $streak-day streak',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: Theme.of(context).brightness == Brightness.dark
                            ? BigPlay.lime
                            : BigPlay.limeDeep,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              _greetingFor(DateTime.now().hour, t),
              style: TextStyle(
                fontSize: 30,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.5,
                height: 1.1,
                color: Theme.of(context).brightness == Brightness.dark
                    ? BigPlay.darkInk
                    : BigPlay.lightInk,
              ),
            ),
            DailyMoneySummary(
              income: dailySales,
              expenses: dailyExpenses,
              savings: dailySavings,
            ),
            const SizedBox(height: 16),
            LayoutBuilder(
              builder: (context, constraints) {
                final stacked = largeText || constraints.maxWidth < 360;
                final saleButton = _buildBigPlayButton(
                  context: context,
                  label: t['addSale'] ?? 'Add Sale',
                  icon: Icons.trending_up_rounded,
                  filled: true,
                  onTap: () => _showTransactionForm(context, 'sale'),
                );
                final expenseButton = _buildBigPlayButton(
                  context: context,
                  label: t['addExpense'] ?? 'Add Expense',
                  icon: Icons.trending_down_rounded,
                  filled: false,
                  onTap: () => _showTransactionForm(context, 'expense'),
                );
                final scanButton = _buildBigPlayButton(
                  context: context,
                  label: t['scanBill'] ?? 'Scan',
                  icon: Icons.camera_alt_rounded,
                  filled: false,
                  onTap: () => _handleBillScan(context),
                  square: !stacked,
                );

                if (stacked) {
                  return Column(
                    children: [
                      saleButton,
                      const SizedBox(height: 12),
                      expenseButton,
                      const SizedBox(height: 12),
                      scanButton,
                    ],
                  );
                }

                return Row(
                  children: [
                    Expanded(flex: 2, child: saleButton),
                    const SizedBox(width: 10),
                    Expanded(flex: 1.4, child: expenseButton),
                    const SizedBox(width: 10),
                    scanButton,
                  ],
                );
              },
            ),
            const SizedBox(height: 16),
            if (mpesaTx != null) _buildMpesaToast(context, mpesaTx),
            const GoalTrackerCard(),
            const SizedBox(height: 24),
            TransactionList(
              transactions: todayTransactions,
              onEdit: (transaction) => _showTransactionForm(
                context,
                transaction.type,
                editingTransaction: transaction,
              ),
              onDelete: (id) async {
                try {
                  await provider.deleteTransaction(id);
                } catch (e) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('Delete failed: ${e.toString()}')),
                    );
                  }
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  /// Big Play pill button: lime filled primary or outlined surface pill.
  Widget _buildBigPlayButton({
    required BuildContext context,
    required String label,
    required IconData icon,
    required bool filled,
    required VoidCallback onTap,
    bool square = false,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? BigPlay.lime : BigPlay.limeDeep;
    final surface = isDark ? BigPlay.darkSurface : BigPlay.lightSurface;
    final lineColor = isDark ? BigPlay.darkLine : BigPlay.lightLine;
    final ink = isDark ? BigPlay.darkInk : BigPlay.lightInk;
    final danger = isDark ? const Color(0xFFFF7A85) : BigPlay.dangerDeep;
    final isExpense = icon == Icons.trending_down_rounded;

    final Color fg = filled
        ? (isDark ? const Color(0xFF04150A) : Colors.white)
        : (isExpense ? danger : ink);

    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: square ? 52 : null,
        width: square ? 52 : null,
        padding: square ? EdgeInsets.zero : const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(
          color: filled ? accent : surface,
          borderRadius: BorderRadius.circular(999),
          border: filled ? null : Border.all(color: lineColor, width: 1.5),
          boxShadow: [
            BoxShadow(
              color: (filled ? accent : Colors.black)
                  .withValues(alpha: isDark ? 0.35 : 0.18),
              blurRadius: 14,
              offset: const Offset(0, 5),
            ),
          ],
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: fg, size: square ? 22 : 20),
            if (!square) ...[
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: fg,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  int _computeStreak(List<Transaction> txs) {
    final days = txs
        .map((t) => DateTime(t.date.year, t.date.month, t.date.day))
        .toSet();
    if (days.isEmpty) return 0;
    final now = DateTime.now();
    var cursor = DateTime(now.year, now.month, now.day);
    if (!days.contains(cursor)) {
      cursor = cursor.subtract(const Duration(days: 1));
      if (!days.contains(cursor)) return 0;
    }
    int streak = 0;
    while (days.contains(cursor)) {
      streak++;
      cursor = cursor.subtract(const Duration(days: 1));
    }
    return streak;
  }

  String _greetingFor(int hour, Map<String, String> t) {
    if (hour < 12) return t['goodMorning'] ?? 'Good morning';
    if (hour < 17) return t['goodAfternoon'] ?? 'Good afternoon';
    return t['goodEvening'] ?? 'Good evening';
  }

  Widget _buildMpesaToast(BuildContext context, Transaction tx) {
    final provider = Provider.of<AppProvider>(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? BigPlay.lime : BigPlay.limeDeep;
    final ink = isDark ? BigPlay.darkInk : BigPlay.lightInk;
    final party =
        (tx.counterpartyName?.trim().isNotEmpty ?? false)
            ? ' from ${tx.counterpartyName!.trim()}'
            : '';
    final sign = (tx.type == 'sale' || tx.type == 'savings') ? '+' : '−';

    return CustomPaint(
      painter: _DashedRoundedRectPainter(
        color: accent.withValues(alpha: 0.6),
        radius: 16,
      ),
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(Icons.notifications_rounded, size: 16, color: accent),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'M-Pesa · $sign${provider.formatCurrency(tx.amount)}$party',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 11, fontWeight: FontWeight.w700, color: ink),
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: accent,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                provider.translations['addedChip'] ?? 'Added ✓',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                  color: isDark
                      ? const Color(0xFF04150A)
                      : Colors.white,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _enableMpesaImport(BuildContext context) async {
    final provider = Provider.of<AppProvider>(context, listen: false);
    final rationale = provider.translations['permissionRationale'] ??
        'SMS access lets StocKipa detect incoming M-PESA transactions.';
    final prefs = await SharedPreferences.getInstance();
    var status = await Permission.sms.status;

    if (!status.isGranted) {
      final alreadyRequested =
          prefs.getBool('sms_permission_requested') ?? false;
      if (alreadyRequested ||
          status.isPermanentlyDenied ||
          status.isRestricted) {
        if (!context.mounted) return;
        _showPermissionSettingsMessage(
          context,
          rationale,
        );
        return;
      }

      status = await Permission.sms.request();
      await prefs.setBool('sms_permission_requested', true);
    }

    await provider.refreshPermissionStatuses();
    if (!status.isGranted) {
      if (!context.mounted) return;
      _showPermissionSettingsMessage(
        context,
        rationale,
      );
      return;
    }

    await provider.syncMpesaTransactions();
  }

  Future<void> _handleBillScan(BuildContext context) async {
    final t = Provider.of<AppProvider>(context, listen: false).translations;
    final prefs = await SharedPreferences.getInstance();
    var cameraStatus = await Permission.camera.status;

    if (!cameraStatus.isGranted) {
      final alreadyRequested =
          prefs.getBool('camera_permission_requested') ?? false;
      if (alreadyRequested ||
          cameraStatus.isPermanentlyDenied ||
          cameraStatus.isRestricted) {
        if (context.mounted) {
          _showPermissionSettingsMessage(
            context,
            t['cameraPermissionRequired'] ??
                'Camera permission is required for scanning.',
          );
        }
        return;
      }

      cameraStatus = await Permission.camera.request();
      await prefs.setBool('camera_permission_requested', true);
      if (!cameraStatus.isGranted) {
        if (context.mounted) {
          _showPermissionSettingsMessage(
            context,
            t['cameraPermissionRequired'] ??
                'Camera permission is required for scanning.',
          );
        }
        return;
      }
    }

    if (!context.mounted) return;
    await Provider.of<AppProvider>(context, listen: false)
        .refreshPermissionStatuses();
    final cameras = await availableCameras();
    if (cameras.isEmpty) return;

    if (!context.mounted) return;

    final result = await Navigator.push<Map<String, Object?>>(
      context,
      MaterialPageRoute(
        builder: (context) => CameraScannerScreen(camera: cameras.first),
      ),
    );

    final scannedAmount = result?['amount'];
    if (scannedAmount is num && context.mounted) {
      _showBillScanResultDialog(
        context,
        scannedAmount.toDouble(),
        result?['imagePath'] as String?,
      );
    }
  }

  void _showBillScanResultDialog(
    BuildContext context,
    double detectedAmount,
    String? imagePath,
  ) {
    final provider = Provider.of<AppProvider>(context, listen: false);
    final t = provider.translations;
    final pageContext = context;
    final TextEditingController manualController = TextEditingController(
      text: detectedAmount % 1 == 0
          ? detectedAmount.toInt().toString()
          : detectedAmount.toString(),
    );
    final noteController = TextEditingController();

    // Use standard currency denominations as suggestions
    final List<double> suggestions = [10, 20, 50, 100, 200, 500, 1000];
    if (detectedAmount > 0 && !suggestions.contains(detectedAmount)) {
      suggestions.add(detectedAmount);
    }
    suggestions.sort();

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => StatefulBuilder(builder: (context, setModalState) {
        return Container(
          decoration: BoxDecoration(
            color: Theme.of(context).scaffoldBackgroundColor,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          ),
          padding: EdgeInsets.only(
            top: 24,
            left: 24,
            right: 24,
            bottom: MediaQuery.of(context).viewInsets.bottom + 24,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 20),
                  decoration: BoxDecoration(
                      color: Colors.grey[300],
                      borderRadius: BorderRadius.circular(2)),
                ),
                Text(t['confirmAmount'] ?? 'Confirm Amount',
                    style: const TextStyle(
                        fontSize: 20, fontWeight: FontWeight.bold)),
                const SizedBox(height: 24),
                TextField(
                  controller: manualController,
                  textAlign: TextAlign.center,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  style: const TextStyle(
                      fontSize: 36,
                      fontWeight: FontWeight.bold,
                      color: const Color(0xFF0FA34E)),
                  decoration: InputDecoration(
                    prefixText: provider.getCurrencySymbol(),
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(16)),
                    hintText: '0.00',
                  ),
                  onChanged: (val) => setModalState(() {}),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: noteController,
                  maxLines: 2,
                  decoration: InputDecoration(
                    labelText: t['note'] ?? 'Optional note',
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  children: suggestions
                      .map((s) => ChoiceChip(
                            label: Text(provider.formatCurrency(s)),
                            selected:
                                double.tryParse(manualController.text) == s,
                            onSelected: (sel) {
                              if (sel) {
                                setModalState(() {
                                  manualController.text = s % 1 == 0
                                      ? s.toInt().toString()
                                      : s.toString();
                                });
                              }
                            },
                          ))
                      .toList(),
                ),
                const SizedBox(height: 24),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.green,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 16)),
                        onPressed: () {
                          final val =
                              double.tryParse(manualController.text) ?? 0.0;
                          if (val <= 0) return;
                          final note = noteController.text.trim();
                          Navigator.pop(context);
                          provider
                              .addTransaction(
                            type: 'sale',
                            amount: val,
                            description: note.isEmpty ? 'Cash income' : note,
                            cashNote: note,
                            scannedImagePath: imagePath,
                          )
                              .catchError((Object error) {
                            if (pageContext.mounted) {
                              ScaffoldMessenger.of(pageContext).showSnackBar(
                                SnackBar(
                                    content:
                                        Text('Could not save scan: $error')),
                              );
                            }
                          });
                        },
                        child: Text(t['addSale'] ?? 'Add Sale'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.red,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 16)),
                        onPressed: () {
                          final val =
                              double.tryParse(manualController.text) ?? 0.0;
                          if (val <= 0) return;
                          final note = noteController.text.trim();
                          Navigator.pop(context);
                          provider
                              .addTransaction(
                            type: 'expense',
                            amount: val,
                            description: note.isEmpty ? 'Cash expense' : note,
                            cashNote: note,
                            scannedImagePath: imagePath,
                          )
                              .catchError((Object error) {
                            if (pageContext.mounted) {
                              ScaffoldMessenger.of(pageContext).showSnackBar(
                                SnackBar(
                                    content:
                                        Text('Could not save scan: $error')),
                              );
                            }
                          });
                        },
                        child: Text(t['addExpense'] ?? 'Add Expense'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
              ],
            ),
          ),
        );
      }),
    );
  }

  void _showTransactionForm(BuildContext context, String type,
      {Transaction? editingTransaction, double? initialAmount}) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => TransactionForm(
        type: type,
        editingTransaction: editingTransaction,
        initialAmount: initialAmount,
      ),
    );
  }
}

class MpesaRichText extends StatelessWidget {
  final String text;
  final TextStyle? style;
  final Color? highlightColor;

  const MpesaRichText(
      {super.key, required this.text, this.style, this.highlightColor});

  @override
  Widget build(BuildContext context) {
    final highlight = highlightColor ?? Theme.of(context).colorScheme.primary;
    final List<TextSpan> spans = [];
    final regex = RegExp(
      r'(Confirmed|sent to|paid to|received from|withdrawn|transferred|moved|Balance|KSh|KSH|KES|[\d,]+\.\d{2})',
      caseSensitive: false,
    );

    int lastMatchEnd = 0;
    for (final match in regex.allMatches(text)) {
      if (match.start > lastMatchEnd) {
        spans.add(TextSpan(text: text.substring(lastMatchEnd, match.start)));
      }
      spans.add(TextSpan(
        text: match.group(0),
        style: TextStyle(fontWeight: FontWeight.bold, color: highlight),
      ));
      lastMatchEnd = match.end;
    }
    if (lastMatchEnd < text.length) {
      spans.add(TextSpan(text: text.substring(lastMatchEnd)));
    }
    return Text.rich(TextSpan(children: spans), style: style);
  }
}

class ScannedValue {
  final double amount;
  final bool isHighConfidence;
  final String imagePath;
  ScannedValue({
    required this.amount,
    required this.isHighConfidence,
    required this.imagePath,
  });
}

// ==================== REAL-TIME OCR SCANNER ====================

class CameraScannerScreen extends StatefulWidget {
  final CameraDescription camera;
  const CameraScannerScreen({super.key, required this.camera});

  @override
  State<CameraScannerScreen> createState() => _CameraScannerScreenState();
}

class _CameraScannerScreenState extends State<CameraScannerScreen> {
  late CameraController _controller;
  CurrencyDetector? _detector;
  final TextRecognizer _textRecognizer =
      TextRecognizer(script: TextRecognitionScript.latin);
  final FlutterTts _tts = FlutterTts();

  bool _isProcessing = false;
  bool _showFlash = false;
  bool _isModelLoaded = false;
  bool _isTorchOn = false;
  bool _isAutoMode = false;
  final List<ScannedValue> _scannedList = [];
  List<Recognition> _recognitions = [];

  @override
  void initState() {
    super.initState();
    // Using medium for faster AI inference and better real-time performance
    _controller = CameraController(widget.camera, ResolutionPreset.medium,
        enableAudio: false);
    _detector = CurrencyDetector();
    _detector!.loadModel().then((_) {
      if (mounted) setState(() => _isModelLoaded = true);
    }).catchError((e) {
      debugPrint('Model load error: $e');
    });
    _initTts();
    _controller.initialize().then((_) {
      if (!mounted) return;
      // Ensure focus is ready
      _controller.setFocusMode(FocusMode.auto);
      setState(() => {});
    }).catchError((e) {
      debugPrint('Camera initialization error: $e');
    });
  }

  Future<void> _initTts() async {
    final provider = Provider.of<AppProvider>(context, listen: false);
    String langCode = provider.settings.language;

    // Map basic language codes to standard locale strings required by TTS engines.
    // For example, 'sw' is mapped to 'sw-KE' to ensure Kenyan Swahili pronunciation.
    if (langCode == 'sw') langCode = 'sw-KE';
    if (langCode == 'en') langCode = 'en-US';

    await _tts.setLanguage(langCode);
    await _tts.setSpeechRate(0.5);
    await _tts.setVolume(1.0);
    await _tts.setPitch(1.0);
  }

  Future<void> _speak(String text) async {
    await _tts.speak(text);
  }

  @override
  void dispose() {
    if (_isTorchOn) _controller.setFlashMode(FlashMode.off);
    _controller.dispose();
    _detector?.close();
    _textRecognizer.close();
    super.dispose();
  }

  Future<void> _toggleFlash() async {
    if (!_controller.value.isInitialized) return;
    try {
      final newMode = _isTorchOn ? FlashMode.off : FlashMode.torch;
      await _controller.setFlashMode(newMode);
      setState(() => _isTorchOn = !_isTorchOn);
      AppProvider.channel
          .invokeMethod('toggleFlash', {'status': _isTorchOn}).ignore();
    } catch (e) {
      debugPrint('Flash toggle error: $e');
    }
  }

  Future<void> _takePhotoAndProcess({bool silent = false}) async {
    if (_isProcessing || !_controller.value.isInitialized) return;

    if (mounted) {
      setState(() {
        _isProcessing = true;
        if (!silent) _showFlash = true;
      });
    }

    if (!silent) {
      // Trigger haptic feedback for physical confirmation of the manual capture
      HapticFeedback.mediumImpact();
      AppProvider.channel.invokeMethod('triggerCaptureFeedback').ignore();
    }

    try {
      XFile photo;
      // Use a faster capture method if possible or just standard takePicture
      // Note: We use takePicture in a loop for auto-mode to maintain quality
      photo = await _controller.takePicture();

      if (mounted) setState(() => _showFlash = false);

      if (!mounted) return;
      final provider = Provider.of<AppProvider>(context, listen: false);
      final directory = await getApplicationDocumentsDirectory();
      final scansDirectory = Directory(
        '${directory.path}${Platform.pathSeparator}cash_scans',
      );
      await scansDirectory.create(recursive: true);
      final imageFile = File(
        '${scansDirectory.path}${Platform.pathSeparator}${DateTime.now().microsecondsSinceEpoch}.jpg',
      );
      await File(photo.path).copy(imageFile.path);

      double? ocrAmount;
      try {
        final recognizedText = await _textRecognizer.processImage(
          InputImage.fromFilePath(imageFile.path),
        );
        ocrAmount = readKenyanNoteDenomination(recognizedText.text)?.toDouble();
      } catch (error) {
        debugPrint('Cash note OCR failed: $error');
      }
      final List<Recognition> results = _isModelLoaded && _detector != null
          ? await _detector!.predict(imageFile)
          : <Recognition>[];

      if (mounted) setState(() => _recognitions = results);

      if (results.isEmpty && ocrAmount == null) {
        if (mounted && !silent) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(provider.translations['noResultsFound'] ??
                  'Detection returned no results.')));
        }
        return;
      }

      // Threshold tuning:
      // Manual scan: > 25% (Be more permissive for manual taps)
      // Auto scan: > 65% for a reliable automatic "lock"
      final threshold = silent ? 0.65 : 0.25;
      final topResult = results.isEmpty ? null : results.first;
      final confidence = topResult?.score ?? 0;
      final denomination = selectKenyanDenomination(
        recognitions: results,
        ocrDenomination: ocrAmount?.toInt(),
        minimumConfidence: threshold,
      );

      if (denomination != null) {
        final announcement = (provider.translations['currencyAnnouncement'] ??
                '{symbol} {amount}')
            .replaceAll('{symbol}', provider.getCurrencySymbol())
            .replaceAll('{amount}', provider.formatAmount(denomination));

        _speak(announcement);

        if (silent) {
          HapticFeedback.lightImpact();
        }
        setState(() => _scannedList.add(ScannedValue(
              amount: denomination.toDouble(),
              isHighConfidence: ocrAmount != null || confidence > 0.85,
              imagePath: imageFile.path,
            )));
      } else if (mounted && !silent) {
        // Only show "unclear" messages for manual taps to avoid spamming in auto-mode
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(provider.translations['unclearDetection'] ??
                'Unclear detection. Try centering the bill or better lighting.')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Capture Error: ${e.toString()}')));
      }
    } finally {
      if (mounted) {
        setState(() {
          _isProcessing = false;
          _showFlash = false;
        });

        // If auto-mode is still on and we haven't hit a high-confidence result yet,
        // or we want to continue scanning more bills, schedule the next frame.
        if (_isAutoMode && mounted) {
          Future.delayed(const Duration(milliseconds: 500),
              () => _takePhotoAndProcess(silent: true));
        }
      }
    }
  }

  void _toggleAutoMode() {
    setState(() {
      _isAutoMode = !_isAutoMode;
      if (_isAutoMode) _takePhotoAndProcess(silent: true);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_controller.value.isInitialized) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final provider = Provider.of<AppProvider>(context, listen: false);
    final double totalAccumulated =
        _scannedList.fold(0, (sum, item) => sum + item.amount);
    final bool isReady = _controller.value.isInitialized;
    final t = provider.translations;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Center(child: CameraPreview(_controller)),
          if (_recognitions.isNotEmpty)
            Positioned.fill(
              child: CustomPaint(
                painter: BoundingBoxPainter(
                  _recognitions,
                  MediaQuery.textScalerOf(context),
                ),
              ),
            ),
          if (!isReady)
            Container(
              color: Colors.black87,
              child: Center(
                  child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(color: Colors.white),
                  const SizedBox(height: 16),
                  Text(t['modelLoading'] ?? 'Preparing AI...',
                      style: const TextStyle(color: Colors.white))
                ],
              )),
            ),
          if (_showFlash && isReady)
            Positioned.fill(
              child: Container(color: Colors.white),
            ),
          Container(
              decoration: BoxDecoration(
                  color: Colors.black
                      .withValues(alpha: 0.2))), // Less tint for clarity
          Center(
              child: Container(
                  width: 280,
                  height: 180,
                  decoration: BoxDecoration(
                      border: Border.all(
                          color: Colors.white.withValues(alpha: 0.8), width: 2),
                      borderRadius: BorderRadius.circular(20)))),
          Positioned(
              top: 60,
              left: 20,
              child: CircleAvatar(
                  backgroundColor: Colors.black54,
                  child: IconButton(
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                      onPressed: () => Navigator.pop(context)))),
          Positioned(
            top: 60,
            left: 80,
            child: ChoiceChip(
              label: Text(
                  _isAutoMode
                      ? (t['autoOn'] ?? "AUTO: ON")
                      : (t['autoOff'] ?? "AUTO: OFF"),
                  style: const TextStyle(
                      color: Colors.white, fontWeight: FontWeight.bold)),
              selected: _isAutoMode,
              selectedColor: const Color(0xFF0FA34E),
              backgroundColor: Colors.black54,
              onSelected: (_) => _toggleAutoMode(),
            ),
          ),
          Positioned(
              top: 60,
              right: 20,
              child: CircleAvatar(
                  backgroundColor: _isTorchOn ? Colors.yellow : Colors.black54,
                  child: IconButton(
                      icon: Icon(_isTorchOn ? Icons.flash_on : Icons.flash_off,
                          color: _isTorchOn ? Colors.black : Colors.white),
                      onPressed: _toggleFlash))),
          Positioned(
            bottom: 30,
            left: 20,
            right: 20,
            child: Column(
              children: [
                if (_scannedList.isNotEmpty) ...[
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: _scannedList.asMap().entries.map((entry) {
                      final idx = entry.key;
                      final item = entry.value;
                      return Chip(
                        avatar: Icon(Icons.circle,
                            size: 10,
                            color: item.isHighConfidence
                                ? Colors.green
                                : Colors.orange),
                        backgroundColor: Colors.white,
                        label: Text(
                          "${item.isHighConfidence ? 'High Confidence' : 'Best Guess'}: ${provider.formatCurrency(item.amount)}",
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 12, fontWeight: FontWeight.bold),
                        ),
                        onDeleted: () =>
                            setState(() => _scannedList.removeAt(idx)),
                        deleteIcon: const Icon(Icons.close, size: 14),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 12),
                ],
                if (_isProcessing)
                  const CircularProgressIndicator(color: Colors.white),
                const SizedBox(height: 20),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 20,
                  runSpacing: 12,
                  children: [
                    FloatingActionButton.large(
                        onPressed: _takePhotoAndProcess,
                        backgroundColor: Colors.white,
                        child: const Icon(Icons.camera_alt,
                            color: const Color(0xFF0FA34E), size: 40)),
                    if (_scannedList.isNotEmpty) ...[
                      FloatingActionButton.extended(
                        onPressed: () => Navigator.pop(
                          context,
                          <String, Object?>{
                            'amount': totalAccumulated,
                            'imagePath': _scannedList.last.imagePath,
                          },
                        ),
                        backgroundColor: Colors.green,
                        label: Text(
                          "${t['useTotal'] ?? 'USE TOTAL'}: ${provider.formatCurrency(totalAccumulated)}",
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontWeight: FontWeight.bold, color: Colors.white),
                        ),
                        icon: const Icon(Icons.check, color: Colors.white),
                      ),
                    ]
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class BoundingBoxPainter extends CustomPainter {
  final List<Recognition> recognitions;
  final TextScaler textScaler;

  BoundingBoxPainter(this.recognitions, this.textScaler);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xFF0FA34E)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0;

    for (var recognition in recognitions) {
      final rect = Rect.fromLTRB(
        recognition.location.left * size.width,
        recognition.location.top * size.height,
        recognition.location.right * size.width,
        recognition.location.bottom * size.height,
      );
      canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(8)), paint);

      final textSpan = TextSpan(
        text:
            "${recognition.label} ${(recognition.score * 100).toStringAsFixed(0)}%",
        style: const TextStyle(
            color: Colors.white,
            fontSize: 14,
            fontWeight: FontWeight.bold,
            backgroundColor: const Color(0xFF0FA34E)),
      );
      final textPainter = TextPainter(
        text: textSpan,
        textDirection: ui.TextDirection.ltr,
        textScaler: textScaler,
      );
      textPainter.layout();
      textPainter.paint(canvas, Offset(rect.left, rect.top - 20));
    }
  }

  @override
  bool shouldRepaint(CustomPainter oldDelegate) => true;
}
// ==================== TRACKING PAGE ====================

class TrackingPage extends StatefulWidget {
  const TrackingPage({super.key});

  @override
  State<TrackingPage> createState() => _TrackingPageState();
}

class _TrackingPageState extends State<TrackingPage> {
  int modeIndex = 0;
  String searchQuery = '';
  DateTime? filterDate;
  late final PageController modeController;

  @override
  void initState() {
    super.initState();
    modeController = PageController(initialPage: modeIndex);
  }

  @override
  void dispose() {
    modeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;

    // Build base filtered list by search text or selected date
    final filteredTransactions = provider.transactions.where((transaction) {
      final matchesSearch = searchQuery.isEmpty ||
          transaction.description
              .toLowerCase()
              .contains(searchQuery.toLowerCase()) ||
          transaction.amount.toString().contains(searchQuery);

      if (!matchesSearch) return false;
      if (filterDate != null) {
        // If a specific date is selected, only include that day's transactions
        final sel = filterDate!;
        return transaction.date.year == sel.year &&
            transaction.date.month == sel.month &&
            transaction.date.day == sel.day;
      }
      return true;
    }).toList();

    // mode controller initialized in initState

    return Container(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Builder(builder: (context) {
              final header = Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 12),
                    Text(
                      t['tracking'] ?? 'Tracking',
                      style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.5,
                        color: Theme.of(context).brightness == Brightness.dark
                            ? BigPlay.lime
                            : BigPlay.lightInk,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      t['viewSearchTransactions'] ??
                          'View and search your transactions',
                      style: TextStyle(
                        color: Theme.of(context).brightness == Brightness.dark
                            ? Colors.white70
                            : Colors.black54,
                      ),
                    ),
                    const SizedBox(height: 20),
                    Container(
                      decoration: BoxDecoration(
                        color: Theme.of(context).brightness == Brightness.dark
                            ? Colors.white.withValues(alpha: 0.1)
                            : Colors.white.withValues(alpha: 0.8),
                        borderRadius: BorderRadius.circular(20),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.1),
                            blurRadius: 20,
                          ),
                        ],
                      ),
                      child: TextField(
                        onChanged: (value) =>
                            setState(() => searchQuery = value),
                        decoration: InputDecoration(
                          hintText: t['search'] ?? 'Search...',
                          prefixIcon: const Icon(Icons.search),
                          border: InputBorder.none,
                          contentPadding: const EdgeInsets.all(16),
                          suffixIcon: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (filterDate != null)
                                IconButton(
                                  icon: const Icon(Icons.close),
                                  onPressed: () =>
                                      setState(() => filterDate = null),
                                ),
                              IconButton(
                                icon: const Icon(Icons.calendar_today),
                                onPressed: () async {
                                  final picked = await showDatePicker(
                                    context: context,
                                    initialDate: DateTime.now(),
                                    firstDate: DateTime(2000),
                                    lastDate: DateTime.now()
                                        .add(const Duration(days: 3650)),
                                  );
                                  if (picked != null) {
                                    setState(() => filterDate = picked);
                                  }
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    const SizedBox(height: 20),
                    // Daily High-Level Summary Card
                    if (modeIndex == 0 || modeIndex == 1)
                      Builder(builder: (context) {
                        final today = DateTime.now();
                        final todayTxs = provider.transactions
                            .where((t) =>
                                t.date.year == today.year &&
                                t.date.month == today.month &&
                                t.date.day == today.day)
                            .toList();
                        final sales = todayTxs
                            .where((t) => t.type == 'sale')
                            .fold(0.0, (sum, t) => sum + t.amount);
                        final expenses = todayTxs
                            .where((t) => t.type == 'expense')
                            .fold(0.0, (sum, t) => sum + t.amount);

                        final savings = todayTxs
                            .where((t) => t.type == 'savings')
                            .fold(0.0, (sum, t) => sum + t.amount);
                        return DailyMoneySummary(
                          income: sales,
                          expenses: expenses,
                          savings: savings,
                          margin: const EdgeInsets.only(bottom: 20),
                        );
                      }),
                    Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: Theme.of(context).brightness == Brightness.dark
                            ? Colors.white.withValues(alpha: 0.1)
                            : Colors.white.withValues(alpha: 0.8),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Row(
                        children: [
                          'allTransactions',
                          'daily',
                          'weekly',
                          'monthly',
                          'yearly',
                        ].asMap().entries.map((entry) {
                          final idx = entry.key;
                          final mode = entry.value;
                          final isSelected = modeIndex == idx;
                          final label = mode == 'allTransactions'
                              ? (t[mode] ?? 'All Transactions')
                              : (t[mode] ?? mode);
                          return Expanded(
                            child: GestureDetector(
                              onTap: () {
                                setState(() => modeIndex = idx);
                                modeController.animateToPage(idx,
                                    duration: const Duration(milliseconds: 300),
                                    curve: Curves.easeInOut);
                              },
                              child: Container(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 12),
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? (Theme.of(context).brightness ==
                                              Brightness.dark
                                          ? BigPlay.lime
                                          : BigPlay.limeDeep)
                                      : null,
                                  borderRadius: BorderRadius.circular(16),
                                ),
                                child: Text(
                                  label,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: isSelected
                                        ? (Theme.of(context).brightness ==
                                                Brightness.dark
                                            ? const Color(0xFF04150A)
                                            : Colors.white)
                                        : null,
                                    fontWeight: isSelected
                                        ? FontWeight.bold
                                        : FontWeight.normal,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                    const SizedBox(height: 20),
                  ],
                ),
              );
              if (MediaQuery.textScalerOf(context).scale(1) < 1.3) {
                return header;
              }
              return ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.55,
                ),
                child: SingleChildScrollView(child: header),
              );
            }),
            Expanded(
              child: PageView(
                physics:
                    const NeverScrollableScrollPhysics(), // Disable horizontal swiping
                controller: modeController,
                onPageChanged: (index) => setState(() => modeIndex = index),
                children: [
                  'all',
                  'daily',
                  'weekly',
                  'monthly',
                  'yearly',
                ].map((viewMode) {
                  List<Transaction> modeTransactions =
                      List.from(filteredTransactions);
                  if (filterDate == null && viewMode == 'daily') {
                    final now = DateTime.now();
                    final todayStart = DateTime(now.year, now.month, now.day);
                    modeTransactions = modeTransactions
                        .where((t) => !t.date.isBefore(todayStart))
                        .toList();
                  }
                  final grouped =
                      groupTransactions(modeTransactions, provider, viewMode);
                  return ListView(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
                    children: grouped.entries
                        .map((e) =>
                            buildGroupCard(context, e.key, e.value, provider))
                        .toList(),
                  );
                }).toList(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Map<String, List<Transaction>> groupTransactions(
      List<Transaction> transactions, AppProvider provider, String viewMode) {
    final Map<String, List<Transaction>> groups = {};

    for (var transaction in transactions) {
      String key;
      switch (viewMode) {
        case 'all':
        case 'daily':
          key = DateFormat.yMMMMEEEEd(Intl.defaultLocale)
              .format(transaction.date);
          break;
        case 'weekly':
          final transactionDate = transaction.date;
          // Calculate the start of the week (Monday)
          final weekStart = transactionDate
              .subtract(Duration(days: transactionDate.weekday - 1));
          // Calculate the end of the week (Sunday)
          final weekEnd = weekStart.add(const Duration(days: 6));
          final formattedWeekStart =
              DateFormat.MMMd(Intl.defaultLocale).format(weekStart);
          final formattedWeekEnd =
              DateFormat.MMMd(Intl.defaultLocale).format(weekEnd);
          final weekNum = getWeekOfMonth(transaction.date);
          final monthYear =
              DateFormat.yMMMM(Intl.defaultLocale).format(transaction.date);
          key =
              '${provider.translations['week'] ?? 'Week'} $weekNum, $monthYear ($formattedWeekStart - $formattedWeekEnd)';
          break;
        case 'monthly':
          key = DateFormat.yMMMM(Intl.defaultLocale).format(transaction.date);
          break;
        case 'yearly':
          key = DateFormat.y(Intl.defaultLocale).format(transaction.date);
          break;
        default:
          key = DateFormat.yMMMMd(Intl.defaultLocale).format(transaction.date);
      }

      groups.putIfAbsent(key, () => []);
      groups[key]!.add(transaction);
    }

    return groups;
  }

  int getWeekOfMonth(DateTime date) {
    // Strict day-of-month grouping: 1-7 (W1), 8-14 (W2), 15-21 (W3), 22-31 (W4+)
    return (((date.day - 1) / 7).floor() + 1).clamp(1, 4);
  }

  Widget buildGroupCard(BuildContext context, String period,
      List<Transaction> transactions, AppProvider provider) {
    final totalSales = transactions
        .where((t) => t.type == 'sale')
        .fold(0.0, (sum, t) => sum + t.amount);
    final totalExpenses = transactions
        .where((t) => t.type == 'expense')
        .fold(0.0, (sum, t) => sum + t.amount);
    final totalSavings = transactions
        .where((t) => t.type == 'savings')
        .fold(0.0, (sum, t) => sum + t.amount);

    if (modeIndex == 4) {
      return buildYearlyReport(context, period, transactions, provider);
    }

    final t = provider.translations;

    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      decoration: BoxDecoration(
        color: Theme.of(context).brightness == Brightness.dark
            ? Colors.white.withValues(alpha: 0.05)
            : Colors.white.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 10,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  period,
                  style: const TextStyle(
                      fontSize: 18, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 16,
                  runSpacing: 8,
                  children: [
                    Text(
                      "${t['moneyIn'] ?? 'Money In'}: ${provider.formatCurrency(totalSales)}",
                      style: const TextStyle(
                          color: const Color(0xFF0FA34E),
                          fontWeight: FontWeight.bold),
                    ),
                    Text(
                      "${t['totalExpenses']}: ${provider.formatCurrency(totalExpenses)}",
                      style: const TextStyle(
                          color: Colors.red, fontWeight: FontWeight.bold),
                    ),
                    Text(
                      "${t['savings'] ?? 'Savings'}: ${provider.formatCurrency(totalSavings)}",
                      style: const TextStyle(
                          color: Colors.green, fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          // Separate manual entries and auto-captured (M-PESA) transactions so they don't mix
          () {
            final manualTxs = transactions
                .where((t) => t.sourceTransactionId == null)
                .toList();
            final autoTxs = transactions
                .where((t) => t.sourceTransactionId != null)
                .toList();
            final List<Widget> txWidgets = [];

            if (manualTxs.isNotEmpty) {
              txWidgets.add(Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Text(
                  provider.translations['manualEntrySection'] ??
                      'Manual Entries',
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 14),
                ),
              ));
              txWidgets.addAll(manualTxs.map((transaction) {
                final Color effectiveColor = transaction.type == 'sale'
                    ? const Color(0xFF0FA34E)
                    : transaction.type == 'savings'
                        ? Colors.green
                        : Colors.red;
                return Material(
                  color: Colors.transparent,
                  child: ListTile(
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    tileColor: effectiveColor.withValues(alpha: 0.05),
                    title: Text(transaction.description,
                        style: const TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 15)),
                    subtitle: Text(
                        DateFormat.yMd().add_jm().format(transaction.date),
                        style:
                            const TextStyle(fontSize: 11, color: Colors.grey)),
                    trailing: Text(provider.formatCurrency(transaction.amount),
                        style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                            color: effectiveColor)),
                  ),
                );
              }).toList());
            }

            if (autoTxs.isNotEmpty) {
              txWidgets.add(Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Text(
                  provider.translations['mpesaSection'] ??
                      'M-Pesa / Auto-captured',
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 14),
                ),
              ));
              txWidgets.addAll(autoTxs
                  .map((transaction) =>
                      buildTransactionTile(context, transaction, provider))
                  .toList());
            }

            return Column(children: txWidgets);
          }(),
        ],
      ),
    );
  }

  Widget buildYearlyReport(BuildContext context, String period,
      List<Transaction> transactions, AppProvider provider) {
    final t = provider.translations;
    final symbol = provider.getCurrencySymbol();
    final tableMinWidth = (MediaQuery.sizeOf(context).width - 48) *
        MediaQuery.textScalerOf(context).scale(10) /
        10;

    // Group transactions by month for the report
    final monthlyStats = List.generate(12, (index) {
      final month = index + 1;
      final monthTxs =
          transactions.where((tx) => tx.date.month == month).toList();
      final sales = monthTxs
          .where((tx) => tx.type == 'sale')
          .fold(0.0, (sum, tx) => sum + tx.amount);
      final expenses = monthTxs
          .where((tx) => tx.type == 'expense')
          .fold(0.0, (sum, tx) => sum + tx.amount);
      final savings = monthTxs
          .where((tx) => tx.type == 'savings')
          .fold(0.0, (sum, tx) => sum + tx.amount);
      return {
        'month': month,
        'sales': sales,
        'expenses': expenses,
        'savings': savings
      };
    });

    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      decoration: BoxDecoration(
        color: Theme.of(context).brightness == Brightness.dark
            ? Colors.white.withValues(alpha: 0.05)
            : Colors.white.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: 0.05), blurRadius: 10)
        ],
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(20),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(period,
                    style: const TextStyle(
                        fontSize: 22, fontWeight: FontWeight.bold)),
                Icon(Icons.analytics_outlined, color: const Color(0xFF0FA34E).withValues(alpha: 0.6)),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: FinanceYearlyChart(
              year: int.tryParse(period) ?? DateTime.now().year,
              currencySymbol: symbol,
            ),
          ),
          const SizedBox(height: 20),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: tableMinWidth),
                child: Table(
                  columnWidths: const {
                    0: FlexColumnWidth(1.2),
                    1: FlexColumnWidth(1),
                    2: FlexColumnWidth(1),
                    3: FlexColumnWidth(1),
                  },
                  children: [
                    TableRow(
                      children: [
                        Padding(
                            padding: const EdgeInsets.symmetric(
                                vertical: 8, horizontal: 2),
                            child: Text(t['month'] ?? 'Month',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 10,
                                    color: Colors.grey))),
                        Padding(
                            padding: const EdgeInsets.symmetric(
                                vertical: 8, horizontal: 2),
                            child: Text(t['moneyIn'] ?? 'In',
                                textAlign: TextAlign.right,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 10,
                                    color: Colors.grey))),
                        Padding(
                            padding: const EdgeInsets.symmetric(
                                vertical: 8, horizontal: 2),
                            child: Text(t['shortExp'] ?? 'Exp',
                                textAlign: TextAlign.right,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 10,
                                    color: Colors.grey))),
                        Padding(
                            padding: const EdgeInsets.symmetric(
                                vertical: 8, horizontal: 2),
                            child: Text(t['shortSav'] ?? 'Sav',
                                textAlign: TextAlign.right,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 10,
                                    color: Colors.grey))),
                      ],
                    ),
                    ...monthlyStats
                        .where((m) =>
                            (m['sales'] as double) > 0 ||
                            (m['expenses'] as double) > 0 ||
                            (m['savings'] as double) > 0)
                        .map((m) {
                      final sales = m['sales'] as double;
                      final expenses = m['expenses'] as double;
                      final savings = m['savings'] as double;
                      return TableRow(
                        children: [
                          Padding(
                              padding: const EdgeInsets.symmetric(
                                  vertical: 8, horizontal: 2),
                              child: Text(
                                  DateFormat.MMM().format(DateTime(
                                      DateTime.now().year, m['month'] as int)),
                                  style: const TextStyle(fontSize: 12))),
                          Padding(
                              padding: const EdgeInsets.symmetric(
                                  vertical: 8, horizontal: 2),
                              child: Text(provider.formatAmount(sales),
                                  textAlign: TextAlign.right,
                                  style: const TextStyle(fontSize: 11))),
                          Padding(
                              padding: const EdgeInsets.symmetric(
                                  vertical: 8, horizontal: 2),
                              child: Text(provider.formatAmount(expenses),
                                  textAlign: TextAlign.right,
                                  style: const TextStyle(fontSize: 11))),
                          Padding(
                              padding: const EdgeInsets.symmetric(
                                  vertical: 8, horizontal: 2),
                              child: Text(provider.formatAmount(savings),
                                  textAlign: TextAlign.right,
                                  style: const TextStyle(fontSize: 11))),
                        ],
                      );
                    }),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 20),
        ],
      ),
    );
  }

  Widget buildReportStat(String label, double amount, String symbol,
      AppProvider provider, Color color) {
    return Column(
      children: [
        Text(label,
            style: const TextStyle(
                fontSize: 10, color: Colors.grey, fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text('$symbol${provider.formatAmount(amount)}',
            style: TextStyle(
                fontSize: 14, fontWeight: FontWeight.bold, color: color)),
      ],
    );
  }

  Widget buildTransactionTile(
      BuildContext context, Transaction transaction, AppProvider provider) {
    final bool isWithdrawal = transaction.category == 'withdrawal' ||
        transaction.description.toLowerCase().contains('withdraw');
    final Color effectiveColor = transaction.type == 'sale'
        ? const Color(0xFF0FA34E)
        : transaction.type == 'savings'
            ? Colors.green
            : Colors.red;
    final bool isIncomeLike =
        transaction.type == 'sale' || transaction.type == 'savings';
    final IconData icon = (isIncomeLike || isWithdrawal)
        ? Icons.trending_up_rounded
        : Icons.trending_down_rounded;

    return ListTile(
      tileColor: effectiveColor.withValues(alpha: 0.05),
      isThreeLine: true,
      leading: CircleAvatar(
        backgroundColor: effectiveColor.withValues(alpha: 0.2),
        child: Icon(
          icon,
          color: effectiveColor,
        ),
      ),
      title: MpesaRichText(
        text: transaction.description,
        highlightColor: effectiveColor,
        style: const TextStyle(fontWeight: FontWeight.w500, fontSize: 14),
      ),
      subtitle: Text(
        DateFormat.yMd().add_jm().format(transaction.date),
        style: const TextStyle(fontSize: 11, color: Colors.grey),
      ),
      trailing: const Icon(Icons.chevron_right, size: 16),
    );
  }
}

// ==================== STOCK PAGE ====================

class StockPage extends StatelessWidget {
  const StockPage({super.key});

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;
    final symbol = provider.getCurrencySymbol();
    final largeText = MediaQuery.textScalerOf(context).scale(1) >= 1.3;
    final singleColumnCards =
        largeText || MediaQuery.sizeOf(context).width < 400;
    final hasStock = provider.stockItems.isNotEmpty;

    final totalValue = provider.stockItems.fold(
      0.0,
      (sum, item) => sum + (item.quantity * item.sellingPrice),
    );

    return Container(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SafeArea(
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 100),
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                final heading = Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 12),
                    Text(
                      t['stockManagement'] ?? 'Inventory',
                      softWrap: true,
                      style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.5,
                        color: Theme.of(context).brightness == Brightness.dark
                            ? BigPlay.lime
                            : BigPlay.lightInk,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${provider.stockItems.length} ${t['items'] ?? 'items'} • ${t['total'] ?? 'Total'}: $symbol${provider.formatAmount(totalValue)}',
                      softWrap: true,
                      style: TextStyle(
                        color: Theme.of(context).brightness == Brightness.dark
                            ? Colors.white70
                            : Colors.black54,
                      ),
                    ),
                  ],
                );
                final isDarkStock = Theme.of(context).brightness == Brightness.dark;
                final addStockButton = Container(
                  decoration: BoxDecoration(
                    color: isDarkStock
                        ? BigPlay.lime
                        : BigPlay.limeDeep,
                    borderRadius: BorderRadius.circular(999),
                    boxShadow: [
                      BoxShadow(
                        color: (isDarkStock
                                ? BigPlay.lime
                                : BigPlay.limeDeep)
                            .withValues(alpha: 0.35),
                        blurRadius: 16,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () => showStockForm(context),
                      borderRadius: BorderRadius.circular(16),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.add, color: Colors.white),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                t['addStock'] ?? 'Add Stock',
                                softWrap: true,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );

                if (singleColumnCards) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      heading,
                      const SizedBox(height: 12),
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: constraints.maxWidth,
                          ),
                          child: addStockButton,
                        ),
                      ),
                    ],
                  );
                }

                return Row(
                  children: [
                    Expanded(child: heading),
                    const SizedBox(width: 12),
                    Flexible(child: addStockButton),
                  ],
                );
              },
            ),
            const SizedBox(height: 24),
            if (!hasStock)
              Container(
                padding: const EdgeInsets.all(48),
                decoration: BoxDecoration(
                  color: Theme.of(context).brightness == Brightness.dark
                      ? Colors.white.withValues(alpha: 0.05)
                      : Colors.white.withValues(alpha: 0.8),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Column(
                  children: [
                    Icon(Icons.inventory_2_rounded,
                        size: 80, color: Colors.grey.shade400),
                    const SizedBox(height: 16),
                    Text(
                      t['noStock'] ?? 'No Stock',
                      style: const TextStyle(
                          fontSize: 18, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      t['noStockDesc'] ?? 'Add some items to get started',
                      style: const TextStyle(color: Colors.grey),
                    ),
                  ],
                ),
              )
            else
              GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: singleColumnCards ? 1 : 2,
                  childAspectRatio: singleColumnCards
                      ? 0.56 / MediaQuery.textScalerOf(context).scale(1)
                      : 0.75,
                  crossAxisSpacing: 16,
                  mainAxisSpacing: 16,
                ),
                itemCount: provider.stockItems.length,
                itemBuilder: (context, index) {
                  final item = provider.stockItems[index];
                  final isCountable = item.mode == 'countable';

                  // Cumulative actual sales for this item across its lifetime
                  double itemTotalSales = provider.transactions
                      .where(
                          (t) => t.stockItemId == item.id && t.type == 'sale')
                      .fold(0.0, (sum, t) => sum + t.amount);

                  double expectedSales = 0.0;
                  double buyingCost = 0.0;
                  double actualProfit = 0.0;
                  double expectedProfit = 0.0;
                  double remainingTarget = 0.0;

                  if (isCountable) {
                    // Mode 1: Calculation based on total stock at start
                    expectedSales = item.initialQuantity * item.sellingPrice;
                    buyingCost = item.initialQuantity * item.buyingPrice;
                    expectedProfit = expectedSales - buyingCost;
                    actualProfit = itemTotalSales -
                        (item.initialQuantity - item.quantity) *
                            item.buyingPrice;
                    remainingTarget = expectedSales - itemTotalSales;
                  } else {
                    // Mode 2: Calculation based on user-defined lump sums
                    expectedSales = item.expectedTotalSales ?? 0.0;
                    buyingCost = item.totalBuyingCost ?? 0.0;
                    expectedProfit = expectedSales - buyingCost;
                    actualProfit = itemTotalSales - buyingCost;
                    remainingTarget = expectedSales - itemTotalSales;
                  }

                  return Container(
                    decoration: BoxDecoration(
                      color: Theme.of(context).brightness == Brightness.dark
                          ? Colors.white.withValues(alpha: 0.05)
                          : Colors.white.withValues(alpha: 0.8),
                      borderRadius: BorderRadius.circular(20),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.05),
                          blurRadius: 10,
                        ),
                      ],
                    ),
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Expanded(
                              child: Text(
                                item.name,
                                style: const TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            PopupMenuButton(
                              icon: const Icon(Icons.more_vert),
                              itemBuilder: (context) => [
                                PopupMenuItem(
                                  child: Text(t['edit'] ?? 'Edit'),
                                  onTap: () {
                                    if (!context.mounted) return;
                                    final parentContext = context;
                                    Future.delayed(Duration.zero, () {
                                      if (!parentContext.mounted) return;
                                      showStockForm(parentContext, item: item);
                                    });
                                  },
                                ),
                                PopupMenuItem(
                                  child: Text(t['delete'] ?? 'Delete'),
                                  onTap: () async {
                                    final currentContext = context;
                                    try {
                                      await Future.delayed(Duration.zero);
                                      if (!currentContext.mounted) return;
                                      await provider.deleteStockItem(item.id);
                                    } catch (e) {
                                      if (currentContext.mounted) {
                                        ScaffoldMessenger.of(currentContext)
                                            .showSnackBar(
                                          SnackBar(
                                              content:
                                                  Text('Delete failed: $e')),
                                        );
                                      }
                                    }
                                  },
                                ),
                              ],
                            ),
                          ],
                        ),
                        if (!singleColumnCards) const Spacer(),
                        buildInfoRow(
                            isCountable
                                ? (t['unitBuyingPrice'] ?? 'Unit Buying Price')
                                : (t['totalBuyingCost'] ?? 'Total Buying Cost'),
                            isCountable
                                ? '$symbol${provider.formatAmount(item.buyingPrice)}'
                                : '$symbol${provider.formatAmount(buyingCost)}'),
                        if (isCountable)
                          buildInfoRow(
                              t['unitSellingPrice'] ?? 'Unit Selling Price',
                              '$symbol${provider.formatAmount(item.sellingPrice)}'),
                        buildInfoRow(
                            t['expectedTotalSales'] ?? 'Expected Money In',
                            '$symbol${provider.formatAmount(expectedSales)}'),
                        buildInfoRow(t['expectedProfit'] ?? 'Exp. Profit',
                            '$symbol${provider.formatAmount(expectedProfit)}',
                            valueColor: const Color(0xFF0FA34E)),
                        const Divider(),
                        if (isCountable)
                          buildInfoRow(t['quantity'] ?? 'Stock Left',
                              '${item.quantity} / ${item.initialQuantity}'),
                        buildInfoRow(t['moneyIn'] ?? 'Money In',
                            '$symbol${provider.formatAmount(itemTotalSales)}',
                            valueColor: Colors.green),
                        buildInfoRow(t['remainingTarget'] ?? 'Rem. Target',
                            '$symbol${provider.formatAmount(remainingTarget.clamp(0, double.infinity))}',
                            valueColor: remainingTarget > 0
                                ? Colors.orange
                                : Colors.green),
                        if (!isCountable)
                          buildInfoRow(t['actualBalance'] ?? 'Actual Balance',
                              '$symbol${provider.formatAmount(actualProfit)}',
                              valueColor: actualProfit >= 0
                                  ? Colors.green
                                  : Colors.red),
                        if (remainingTarget <= 0)
                          const Padding(
                            padding: EdgeInsets.only(top: 4), // Line 1506
                            child: Text('✅',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: Colors.green,
                                    fontWeight: FontWeight
                                        .bold)), // Updated below to use translation
                          ),
                      ],
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget buildInfoRow(String label, String value, {Color? valueColor}) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Expanded(
            flex: 3,
            child: Text(
              label,
              softWrap: true,
              style: const TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 2,
            child: Text(
              value,
              textAlign: TextAlign.end,
              softWrap: true,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: valueColor,
              ),
            ),
          ),
        ],
      ),
    );
  }

  void showStockForm(BuildContext context, {StockItem? item}) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => StockForm(editingItem: item),
    );
  }
}

// ==================== SETTINGS PAGE ====================

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;

    return Container(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SafeArea(
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 100),
          children: [
            const SizedBox(height: 12),
            Text(
              t['settings'] ?? 'Settings',
              style: TextStyle(
                fontSize: 28,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.5,
                color: Theme.of(context).brightness == Brightness.dark
                    ? BigPlay.lime
                    : BigPlay.lightInk,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              t['customizeExperience'] ?? 'Customize your experience',
              style: TextStyle(
                color: Theme.of(context).brightness == Brightness.dark
                    ? Colors.white70
                    : Colors.black54,
              ),
            ),
            const SizedBox(height: 24),
            buildSettingCard(
              context,
              icon: Icons.notifications_active_outlined,
              iconColor: Colors.deepOrange,
              title: t['notificationSettings'] ?? 'Notifications',
              subtitle: provider.notificationPermissionGranted
                  ? (t['notificationSettingsEnabled'] ??
                      'Transaction and goal alerts')
                  : (t['enableNotifications'] ??
                      'Enable notifications for transaction and goal alerts.'),
              child: Material(
                color: Colors.transparent,
                child: SwitchListTile(
                  value: provider.notificationsEnabled,
                  title:
                      Text(t['enableNotifications'] ?? 'Enable notifications'),
                  onChanged: (enabled) async {
                    try {
                      final updated =
                          await provider.setNotificationsEnabled(enabled);
                      if (enabled && !updated && context.mounted) {
                        _showPermissionSettingsMessage(
                          context,
                          t['enableNotifications'] ??
                              'Enable notifications in system settings.',
                        );
                      }
                    } catch (error) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content:
                                Text('Could not update notifications: $error'),
                          ),
                        );
                      }
                    }
                  },
                ),
              ),
            ),
            const SizedBox(height: 16),
            buildSettingCard(
              context,
              icon: Icons.language,
              iconColor: const Color(0xFF0FA34E),
              title: t['language'] ?? 'Language',
              subtitle: t['chooseLanguage'] ?? 'Choose your preferred language',
              child: DropdownButtonFormField<String>(
                key: ValueKey(provider.settings.language),
                initialValue: provider.settings.language,
                isExpanded: true,
                decoration: InputDecoration(
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12)),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                ),
                items: languages.map((lang) {
                  return DropdownMenuItem<String>(
                    value: lang['code'],
                    child: Text('${lang['name']} (${lang['currency']})'),
                  );
                }).toList(),
                onChanged: (String? newCode) {
                  if (newCode != null) {
                    final selectedLang =
                        languages.firstWhere((l) => l['code'] == newCode);
                    provider.updateSettings(
                      language: newCode,
                      currency: selectedLang['currency'],
                    );
                  }
                },
              ),
            ),
            const SizedBox(height: 16),
            buildSettingCard(
              context,
              icon: Icons.payments_outlined,
              iconColor: Colors.green,
              title: t['currency'] ?? 'Currency',
              subtitle: t['chooseCurrency'] ??
                  'Select your preferred currency symbol',
              child: DropdownButtonFormField<String>(
                key: ValueKey(provider.settings.currency),
                initialValue: provider.settings.currency,
                isExpanded: true,
                decoration: InputDecoration(
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12)),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                ),
                items: const [
                  DropdownMenuItem(
                      value: 'CNY', child: Text('Chinese Yuan (¥)')),
                  DropdownMenuItem(value: 'USD', child: Text('US Dollar (\$)')),
                  DropdownMenuItem(
                      value: 'KSH', child: Text('Kenyan Shilling (KSh)')),
                  DropdownMenuItem(value: 'EUR', child: Text('Euro (€)')),
                  DropdownMenuItem(
                      value: 'GBP', child: Text('British Pound (£)')),
                  DropdownMenuItem(
                      value: 'SAR', child: Text('Saudi Riyal (ر.س)')),
                  DropdownMenuItem(
                      value: 'INR', child: Text('Indian Rupee (₹)')),
                ],
                onChanged: (String? newCurrency) {
                  if (newCurrency != null) {
                    provider.updateSettings(currency: newCurrency);
                  }
                },
              ),
            ),
            const SizedBox(height: 16),
            buildSettingCard(
              context,
              icon: provider.settings.darkMode
                  ? Icons.dark_mode
                  : Icons.light_mode,
              iconColor: Colors.purple,
              title: t['darkMode']!,
              subtitle: provider.settings.darkMode
                  ? (t['darkThemeEnabled'] ?? 'Dark theme enabled')
                  : (t['lightThemeEnabled'] ?? 'Light theme enabled'),
              child: Material(
                color: Colors.transparent,
                child: SwitchListTile(
                  value: provider.settings.darkMode,
                  onChanged: (value) =>
                      provider.updateSettings(darkMode: value),
                  title: Text(t['darkMode']!),
                ),
              ),
            ),
            const SizedBox(height: 16),
            buildSettingCard(
              context,
              icon: Icons.info_outline,
              iconColor: const Color(0xFF0E9F8A),
              title: 'App version',
              subtitle: 'Version 1.0.0',
              child: const Text('StocKipa finance tracker'),
            ),
            const SizedBox(height: 16),
            buildSettingCard(
              context,
              icon: Icons.delete_forever,
              iconColor: Colors.red,
              title: t['clearData'] ?? 'Clear Data',
              subtitle:
                  t['removeDataDesc'] ?? 'Remove all transactions and stock',
              child: ElevatedButton(
                onPressed: () async {
                  final confirm = await showDialog<bool>(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: Text(t['clearData'] ?? 'Clear Data'),
                      content: Text(t['clearConfirm'] ??
                          'Are you sure? This cannot be undone.'),
                      actions: [
                        // Line 1609
                        TextButton(
                          onPressed: () => Navigator.pop(context, false),
                          child: Text(t['cancel'] ?? 'Cancel'),
                        ),
                        TextButton(
                          onPressed: () => Navigator.pop(context, true),
                          child: Text(t['clear'] ?? 'Clear',
                              style: const TextStyle(color: Colors.red)),
                        ),
                      ],
                    ),
                  );
                  if (!context.mounted) return;
                  if (confirm == true) {
                    try {
                      await provider.clearAllData();
                    } catch (e) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('Error clearing data: $e')),
                        );
                      }
                    }
                  }
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.red,
                  foregroundColor: Colors.white,
                ),
                child: Text(t['clearData'] ?? 'Clear All Data'),
              ),
            ),
            const SizedBox(height: 24),
            Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: Theme.of(context).brightness == Brightness.dark
                    ? BigPlay.darkSurface
                    : BigPlay.lightSurface,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color: Theme.of(context).brightness == Brightness.dark
                      ? BigPlay.darkLine
                      : BigPlay.lightLine,
                ),
              ),
              child: Column(
                children: [
                  Text(
                    'StocKipa',
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.5,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? BigPlay.lime
                          : BigPlay.lightInk,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    provider.translations['dev_contact_title'] ??
                        'Contact Support',
                    style: const TextStyle(
                        fontWeight: FontWeight.bold, color: Colors.black87),
                  ),
                  const SizedBox(height: 6),
                  _buildSupportContact(
                    Icons.phone_outlined,
                    provider.translations['dev_contact_phone'] ??
                        'Phone: +254 143 374 333',
                  ),
                  _buildSupportContact(
                    Icons.email_outlined,
                    provider.translations['dev_contact_email'] ??
                        'Email: support@injuguna308@gmail.com',
                  ),
                  _buildSupportContact(
                    Icons.chat_outlined,
                    provider.translations['dev_contact_whatsapp'] ??
                        'WhatsApp: +254 114 255 987',
                  ),
                  const SizedBox(height: 6),
                  Text(
                      t['manageBusinessEase'] ??
                          'Manage your business with ease',
                      style: const TextStyle(color: Colors.black54)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSupportContact(IconData icon, String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Icon(icon, size: 18, color: Colors.black54),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              textAlign: TextAlign.start,
              softWrap: true,
              style: const TextStyle(color: Colors.black54),
            ),
          ),
        ],
      ),
    );
  }

  Widget buildSettingCard(
    BuildContext context, {
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required Widget child,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).brightness == Brightness.dark
            ? Colors.white.withValues(alpha: 0.05)
            : Colors.white.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 10,
          ),
        ],
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: iconColor.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: iconColor),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold)),
                    Text(subtitle,
                        style:
                            const TextStyle(fontSize: 12, color: Colors.grey)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          child,
        ],
      ),
    );
  }
}

// ==================== WIDGETS ====================

class TransactionForm extends StatefulWidget {
  final String type;
  final Transaction? editingTransaction;
  final double? initialAmount;

  const TransactionForm({
    super.key,
    required this.type,
    this.editingTransaction,
    this.initialAmount,
  });

  @override
  State<TransactionForm> createState() => _TransactionFormState();
}

/// One row of the cash-sale ledger table.
class _LedgerLine {
  final TextEditingController name;
  final TextEditingController amount;

  _LedgerLine({String nameText = '', String amountText = ''})
      : name = TextEditingController(text: nameText),
        amount = TextEditingController(text: amountText);
}

class _TransactionFormState extends State<TransactionForm> {
  late String selectedType;
  bool mpesaSource = false;
  final List<_LedgerLine> _lines = [];
  late TextEditingController notesController;
  String? selectedStockId;
  double _total = 0;

  @override
  void initState() {
    super.initState();
    final tx = widget.editingTransaction;
    selectedType = tx == null
        ? widget.type
        : (tx.type == 'transfer' ? 'expense' : tx.type);
    mpesaSource = tx?.sourceTransactionId != null;

    String desc = tx?.description ?? '';
    String notes = '';
    if (desc.contains(' (') && desc.endsWith(')')) {
      final parts = desc.split(' (');
      desc = parts[0];
      notes = parts[1].substring(0, parts[1].length - 1);
    }
    // For M-PESA entries show the counterparty, not the whole SMS.
    if (tx != null &&
        tx.sourceTransactionId != null &&
        (tx.counterpartyName?.trim().isNotEmpty ?? false)) {
      desc = tx.counterpartyName!.trim();
    }
    notesController = TextEditingController(text: notes);
    selectedStockId = tx?.stockItemId;

    String amountText = '';
    if (tx != null) {
      amountText = tx.amount % 1 == 0
          ? tx.amount.toInt().toString()
          : tx.amount.toString();
    } else if (widget.initialAmount != null) {
      amountText = widget.initialAmount! % 1 == 0
          ? widget.initialAmount!.toInt().toString()
          : widget.initialAmount!.toString();
    }
    _lines.add(_LedgerLine(nameText: desc, amountText: amountText));
    for (final line in _lines) {
      line.amount.addListener(_recalcTotal);
    }
    _recalcTotal();
  }

  void _recalcTotal() {
    double sum = 0;
    for (final line in _lines) {
      sum += double.tryParse(line.amount.text.trim()) ?? 0;
    }
    if (!mounted) {
      _total = sum;
      return;
    }
    setState(() => _total = sum);
  }

  void _addLine() {
    final line = _LedgerLine();
    line.amount.addListener(_recalcTotal);
    setState(() => _lines.add(line));
  }

  void _removeLine(int index) {
    if (_lines.length == 1) {
      // Always keep at least one line; clear it instead.
      // (clear() fires the amount listener, which calls setState itself)
      _lines.first.name.clear();
      _lines.first.amount.clear();
      return;
    }
    _lines[index].amount.removeListener(_recalcTotal);
    setState(() {
      _lines[index].name.dispose();
      _lines[index].amount.dispose();
      _lines.removeAt(index);
    });
    _recalcTotal();
  }

  @override
  void dispose() {
    for (final line in _lines) {
      line.amount.removeListener(_recalcTotal);
      line.name.dispose();
      line.amount.dispose();
    }
    notesController.dispose();
    super.dispose();
  }

  Future<void> _save(AppProvider provider) async {
    final t = provider.translations;
    final names = _lines
        .map((l) => l.name.text.trim())
        .where((n) => n.isNotEmpty)
        .toList();
    final String defaultName = selectedType == 'savings'
        ? (t['saved'] ?? 'Saved')
        : (selectedType == 'sale'
            ? (t['cashSale'] ?? 'Cash Sale')
            : (t['expense'] ?? 'Expense'));
    final String name = names.isNotEmpty ? names.join(', ') : defaultName;
    final notes = notesController.text.trim();
    final String combinedDesc = notes.isEmpty ? name : '$name ($notes)';
    final int qty = _lines
            .where((l) => (double.tryParse(l.amount.text.trim()) ?? 0) > 0)
            .length;

    try {
      if (widget.editingTransaction != null) {
        await provider.updateTransaction(
          id: widget.editingTransaction!.id,
          amount: _total,
          quantity: qty < 1 ? 1 : qty,
          description: combinedDesc,
          type: selectedType,
          stockItemId: selectedStockId,
          sourceTransactionId: mpesaSource
              ? (widget.editingTransaction!.sourceTransactionId ??
                  'manual_mpesa_${DateTime.now().millisecondsSinceEpoch}')
              : null,
        );
      } else {
        await provider.addTransaction(
          type: selectedType,
          amount: _total,
          quantity: qty < 1 ? 1 : qty,
          description: combinedDesc,
          stockItemId: selectedStockId,
          sourceTransactionId: mpesaSource
              ? 'manual_mpesa_${DateTime.now().millisecondsSinceEpoch}'
              : null,
        );
      }
      if (context.mounted) Navigator.pop(context);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: ${e.toString()}')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;
    final symbol = provider.getCurrencySymbol();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? BigPlay.lime : BigPlay.limeDeep;
    final teal = isDark ? BigPlay.teal : BigPlay.tealDeep;
    final danger = isDark ? BigPlay.danger : BigPlay.dangerDeep;
    final surface = isDark ? BigPlay.darkSurface : BigPlay.lightSurface;
    final lineColor = isDark ? BigPlay.darkLine : BigPlay.lightLine;
    final ink = isDark ? BigPlay.darkInk : BigPlay.lightInk;
    final muted = isDark ? BigPlay.darkMuted : BigPlay.lightMuted;

    final String title = widget.editingTransaction != null
        ? (t['editTransaction'] ?? 'Edit Transaction')
        : (selectedType == 'sale'
            ? (t['newCashSale'] ?? 'New Cash Sale')
            : (selectedType == 'savings'
                ? (t['savings'] ?? 'Savings')
                : (t['newExpense'] ?? 'New Expense')));

    Widget typeChip(String value, String label, IconData icon, Color color,
        Color activeInk) {
      final bool active = selectedType == value;
      return Expanded(
        child: GestureDetector(
          onTap: () => setState(() => selectedType = value),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
              color: active ? color : Colors.transparent,
              borderRadius: BorderRadius.circular(14),
              border: active ? null : Border.all(color: lineColor, width: 1.5),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 15, color: active ? activeInk : muted),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: active ? activeInk : ink,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    Widget sourceChip(bool isMpesa, String label, IconData icon) {
      final bool active = mpesaSource == isMpesa;
      return Expanded(
        child: GestureDetector(
          onTap: () => setState(() => mpesaSource = isMpesa),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 9),
            decoration: BoxDecoration(
              color: active
                  ? accent.withValues(alpha: isDark ? 0.22 : 0.14)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
              border:
                  active ? null : Border.all(color: lineColor, width: 1.5),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 15, color: active ? accent : muted),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: active ? accent : muted,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    Widget stockPicker = selectedType == 'sale'
        ? LayoutBuilder(
            builder: (context, constraints) {
              return DropdownMenu<StockItem>(
                width: constraints.maxWidth,
                enableFilter: true,
                requestFocusOnTap: false,
                label: Text(
                  '${t['itemName'] ?? 'Item Name'} (${t['optional'] ?? 'Optional'})',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                inputDecorationTheme: InputDecorationTheme(
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14)),
                  contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16, vertical: 12),
                ),
                onSelected: (StockItem? item) {
                  // Update controllers FIRST (their listeners call setState),
                  // then rebuild once for the selection itself.
                  if (item != null && _lines.isNotEmpty) {
                    final cur =
                        double.tryParse(_lines.first.amount.text) ?? 0;
                    if (cur == 0) {
                      _lines.first.name.text = item.name;
                      _lines.first.amount.text =
                          item.sellingPrice % 1 == 0
                              ? item.sellingPrice.toInt().toString()
                              : item.sellingPrice.toString();
                    }
                  }
                  setState(() => selectedStockId = item?.id);
                },
                dropdownMenuEntries: provider.stockItems
                    .map((item) => DropdownMenuEntry<StockItem>(
                          value: item,
                          label: item.name,
                        ))
                    .toList(),
              );
            },
          )
        : const SizedBox.shrink();

    final labelStyle = TextStyle(
        fontSize: 10, fontWeight: FontWeight.w800, letterSpacing: 1.1, color: muted);

    final Widget ledgerHeader = Container(
      padding: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: lineColor, width: 1.5)),
      ),
      child: Row(
        children: [
          SizedBox(
              width: 26,
              child: Text('#', style: labelStyle)),
          Expanded(
              flex: 3,
              child: Text((t['item'] ?? 'ITEM').toUpperCase(),
                  style: labelStyle)),
          Expanded(
              flex: 2,
              child: Text((t['amount'] ?? 'AMOUNT').toUpperCase(),
                  style: labelStyle, textAlign: TextAlign.right)),
          const SizedBox(width: 34),
        ],
      ),
    );

    final List<Widget> ledgerRows = [];
    for (int i = 0; i < _lines.length; i++) {
      final line = _lines[i];
      ledgerRows.add(Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 26,
            child: Text('${i + 1}',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: muted)),
          ),
          Expanded(
            flex: 3,
            child: TextField(
              controller: line.name,
              style: TextStyle(
                  fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: t['itemName'] ?? 'Item name',
                hintStyle: TextStyle(
                    color: muted.withValues(alpha: 0.6), fontSize: 12),
              ),
            ),
          ),
          Expanded(
            flex: 2,
            child: TextField(
              controller: line.amount,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              textAlign: TextAlign.right,
              style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w800,
                  color: ink,
                  fontFamily: 'Outfit'),
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                prefixText: '$symbol ',
                prefixStyle: TextStyle(color: muted, fontSize: 10),
              ),
            ),
          ),
          SizedBox(
            width: 34,
            child: IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              icon: Icon(Icons.close,
                  size: 16, color: danger.withValues(alpha: 0.7)),
              onPressed: () => _removeLine(i),
            ),
          ),
        ],
      ));
      if (i < _lines.length - 1) {
        ledgerRows.add(Divider(height: 1, color: lineColor));
      }
    }

    final Widget addLineButton = GestureDetector(
      onTap: _addLine,
      child: Container(
        width: double.infinity,
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: lineColor, width: 1.5),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.add, size: 16, color: accent),
            const SizedBox(width: 4),
            Text(t['addLine'] ?? 'Add line',
                style: TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w800, color: accent)),
          ],
        ),
      ),
    );

    final Widget totalRow = Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: isDark ? 0.14 : 0.09),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Text(t['totalLabel'] ?? 'TOTAL', style: labelStyle.copyWith(color: accent)),
          Expanded(
            child: Text(
              provider.formatCurrency(_total),
              textAlign: TextAlign.right,
              style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.5,
                  color: accent),
            ),
          ),
        ],
      ),
    );

    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    title,
                    softWrap: true,
                    style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.4,
                        color: ink),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: Icon(Icons.close, color: muted),
                ),
              ],
            ),
            const SizedBox(height: 14),

            // --- Type: fix misclassified messages (sale / expense / savings)
            Row(children: [
              typeChip('sale', t['sale'] ?? 'Sale',
                  Icons.trending_up_rounded, accent,
                  isDark ? const Color(0xFF04150A) : Colors.white),
              const SizedBox(width: 8),
              typeChip('expense', t['expense'] ?? 'Expense',
                  Icons.trending_down_rounded, danger, Colors.white),
              const SizedBox(width: 8),
              typeChip('savings', t['savings'] ?? 'Savings',
                  Icons.savings_rounded, teal,
                  isDark ? const Color(0xFF04211C) : Colors.white),
            ]),
            const SizedBox(height: 12),

            // --- Source: Cash (manual) vs M-PESA — move between lists
            Row(children: [
              sourceChip(
                  false, t['cash'] ?? 'Cash', Icons.payments_rounded),
              const SizedBox(width: 8),
              sourceChip(true, t['mpesaSource'] ?? 'M-PESA',
                  Icons.smartphone_rounded),
            ]),
            const SizedBox(height: 4),
            Text(
              t['changeSourceHint'] ??
                  'Switch source to move it between the Cash and M-PESA lists',
              style: TextStyle(fontSize: 10, color: muted),
            ),
            const SizedBox(height: 14),
            stockPicker,
            const SizedBox(height: 6),

            // --- Cash-sale ledger table
            Container(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
              decoration: BoxDecoration(
                color: surface,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: lineColor),
              ),
              child: Column(
                children: [
                  ledgerHeader,
                  ...ledgerRows,
                  addLineButton,
                  totalRow,
                ],
              ),
            ),
            const SizedBox(height: 14),
            Text(
                '${t['description'] ?? 'Additional Notes / Description'} (${t['optional'] ?? 'Optional'})',
                style:
                    TextStyle(fontWeight: FontWeight.bold, color: ink)),
            const SizedBox(height: 8),
            TextField(
              controller: notesController,
              maxLines: 2,
              style: TextStyle(color: ink),
              decoration: InputDecoration(
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14)),
                contentPadding: const EdgeInsets.all(14),
                hintText: t['extraDetailsHint'] ?? 'Any extra details...',
                hintStyle: TextStyle(color: muted, fontSize: 12),
              ),
            ),
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: _total <= 0 ? null : () => _save(provider),
                style: ElevatedButton.styleFrom(
                  backgroundColor: accent,
                  disabledBackgroundColor:
                      accent.withValues(alpha: isDark ? 0.2 : 0.15),
                  foregroundColor:
                      isDark ? const Color(0xFF04150A) : Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(999)),
                  elevation: 0,
                ),
                child: Text(
                  widget.editingTransaction != null
                      ? (t['update'] ?? 'Update')
                      : (t['save'] ?? 'Save'),
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w800),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Center(
              child: TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(t['cancel'] ?? 'Cancel',
                    style: TextStyle(color: muted)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class GoalTrackerCard extends StatelessWidget {
  const GoalTrackerCard({super.key});

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;
    final symbol = provider.getCurrencySymbol();

    final targetsSet = provider.dailySaleTarget > 0 ||
        provider.dailyExpenseLimit > 0 ||
        provider.dailySavingTarget > 0;
    if (!targetsSet) return const SizedBox.shrink();

    final totals = provider.getGoalPeriodTotals();
    final String periodLabel = t[provider.goalPeriod] ?? provider.goalPeriod;

    return Container(
      margin: const EdgeInsets.only(top: 24),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: Theme.of(context).brightness == Brightness.dark
              ? [const Color(0xFF1E293B), const Color(0xFF0F172A)]
              : [Colors.white, const Color(0xFFF1F5F9)],
        ),
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withValues(alpha: 0.05),
              blurRadius: 10,
              offset: const Offset(0, 4)),
        ],
        border: Border.all(color: const Color(0xFF0FA34E).withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  '🎯 ${t['activeGoals'] ?? 'Active Goals'} ($periodLabel)',
                  softWrap: true,
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 16),
                ),
              ),
              const Icon(Icons.auto_graph, size: 18, color: Color(0xFF0FA34E)),
            ],
          ),
          const SizedBox(height: 16),
          if (provider.dailySaleTarget > 0)
            buildGoalProgress(
              t['saleTarget'] ?? 'Sale Target',
              totals['sales']!,
              provider.dailySaleTarget,
              symbol,
              const Color(0xFF0FA34E),
              provider,
            ),
          if (provider.dailyExpenseLimit > 0)
            buildGoalProgress(
              t['expenseLimit'] ?? 'Expense Limit',
              totals['expenses']!,
              provider.dailyExpenseLimit,
              symbol,
              Colors.red,
              provider,
              isLimit: true,
            ),
          if (provider.dailySavingTarget > 0)
            buildGoalProgress(
              t['savingTarget'] ?? 'Saving Goal',
              totals['savings']!,
              provider.dailySavingTarget,
              symbol,
              const Color(0xFF0E9F8A),
              provider,
            ),
        ],
      ),
    );
  }

  Widget buildGoalProgress(String label, double current, double target,
      String symbol, Color color, AppProvider provider,
      {bool isLimit = false}) {
    final progress = (current / target).clamp(0.0, 1.0);
    final isMet = isLimit ? current <= target : current >= target;

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  softWrap: true,
                  style: const TextStyle(
                    fontSize: 12,
                    color: Colors.grey,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${provider.formatCurrency(current)} / ${provider.formatCurrency(target)}',
                  textAlign: TextAlign.end,
                  softWrap: true,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: isMet
                        ? const Color(0xFF0E9F8A)
                        : (isLimit ? Colors.red : Colors.grey),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 10,
              backgroundColor: color.withValues(alpha: 0.16),
              valueColor: AlwaysStoppedAnimation<Color>(color),
            ),
          ),
        ],
      ),
    );
  }
}

class DailyGoalsForm extends StatefulWidget {
  const DailyGoalsForm({super.key});

  @override
  State<DailyGoalsForm> createState() => _DailyGoalsFormState();
}

class _DailyGoalsFormState extends State<DailyGoalsForm> {
  late TextEditingController saleController;
  late TextEditingController expenseController;
  late TextEditingController savingController;
  String selectedPeriod = 'daily';
  DateTime? customStart;
  DateTime? customEnd;

  Future<void> _requestGoalNotificationPermission() async {
    var status = await Permission.notification.status;
    if (status.isGranted) return;

    final prefs = await SharedPreferences.getInstance();
    final alreadyRequested =
        prefs.getBool('notification_permission_requested') ?? false;
    if (alreadyRequested || status.isPermanentlyDenied || status.isRestricted) {
      if (mounted) {
        _showPermissionSettingsMessage(
          context,
          Provider.of<AppProvider>(context, listen: false)
                  .translations['enableNotifications'] ??
              'Notifications are needed for goal alerts.',
        );
      }
      return;
    }

    status = await Permission.notification.request();
    await prefs.setBool('notification_permission_requested', true);
    if (!status.isGranted && mounted) {
      _showPermissionSettingsMessage(
        context,
        Provider.of<AppProvider>(context, listen: false)
                .translations['enableNotifications'] ??
            'Notifications are needed for goal alerts.',
      );
    }
  }

  @override
  void initState() {
    super.initState();
    final provider = Provider.of<AppProvider>(context, listen: false);
    saleController = TextEditingController(
        text: provider.dailySaleTarget > 0
            ? provider.dailySaleTarget.toString()
            : '');
    expenseController = TextEditingController(
        text: provider.dailyExpenseLimit > 0
            ? provider.dailyExpenseLimit.toString()
            : '');
    savingController = TextEditingController(
        text: provider.dailySavingTarget > 0
            ? provider.dailySavingTarget.toString()
            : '');
    selectedPeriod = provider.goalPeriod;
    customStart = provider._customStartDate ?? DateTime.now();
    customEnd =
        provider._customEndDate ?? DateTime.now().add(const Duration(days: 7));
  }

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;
    final symbol = provider.getCurrencySymbol();
    final largeText = MediaQuery.textScalerOf(context).scale(1) >= 1.3 ||
        MediaQuery.sizeOf(context).width < 380;

    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
        left: 24,
        right: 24,
        top: 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    t['businessGoals'] ?? 'Business Goals',
                    softWrap: true,
                    style: const TextStyle(
                        fontSize: 22, fontWeight: FontWeight.bold),
                  ),
                ),
                IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close)),
              ],
            ),
            const SizedBox(height: 16),
            Text(t['goalPeriod'] ?? 'Goal Period',
                style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            if (largeText)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: ['daily', 'weekly', 'monthly', 'yearly', 'custom']
                    .map(
                      (period) => ChoiceChip(
                        label: Text(t[period] ?? period),
                        selected: selectedPeriod == period,
                        onSelected: (_) =>
                            setState(() => selectedPeriod = period),
                      ),
                    )
                    .toList(),
              )
            else
              SegmentedButton<String>(
                segments: [
                  ButtonSegment(
                      value: 'daily', label: Text(t['daily'] ?? 'Daily')),
                  ButtonSegment(
                      value: 'weekly', label: Text(t['weekly'] ?? 'Weekly')),
                  ButtonSegment(
                      value: 'monthly', label: Text(t['monthly'] ?? 'Monthly')),
                  ButtonSegment(
                      value: 'yearly', label: Text(t['yearly'] ?? 'Yearly')),
                  ButtonSegment(
                      value: 'custom', label: Text(t['custom'] ?? 'Custom')),
                ],
                selected: {selectedPeriod},
                onSelectionChanged: (newSelection) =>
                    setState(() => selectedPeriod = newSelection.first),
              ),
            const SizedBox(height: 16),
            if (selectedPeriod == 'custom') ...[
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        final picked = await showDatePicker(
                          context: context,
                          initialDate: customStart ?? DateTime.now(),
                          firstDate: DateTime(2000),
                          lastDate: DateTime(2100),
                          helpText: t['selectStartDate'] ?? 'Select Start Date',
                        );
                        if (picked != null) {
                          setState(() => customStart = picked);
                        }
                      },
                      icon: const Icon(Icons.calendar_today, size: 16),
                      label: Text(customStart == null
                          ? (t['startDate'] ?? 'Start Date')
                          : DateFormat.yMMMd().format(customStart!)),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        final picked = await showDatePicker(
                          context: context,
                          initialDate: customEnd ?? DateTime.now(),
                          firstDate: customStart ?? DateTime(2000),
                          lastDate: DateTime(2100),
                          helpText: t['selectEndDate'] ?? 'Select End Date',
                        );
                        if (picked != null) setState(() => customEnd = picked);
                      },
                      icon: const Icon(Icons.event, size: 16),
                      label: Text(customEnd == null
                          ? (t['endDate'] ?? 'End Date')
                          : DateFormat.yMMMd().format(customEnd!)),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
            ],
            buildGoalField(t['saleTarget'] ?? 'Daily Sale Target',
                saleController, symbol, const Color(0xFF0FA34E)),
            const SizedBox(height: 12),
            buildGoalField(t['expenseLimit'] ?? 'Daily Expense Limit',
                expenseController, symbol, Colors.red),
            const SizedBox(height: 12),
            buildGoalField(t['savingTarget'] ?? 'Daily Saving Target',
                savingController, symbol, const Color(0xFF0E9F8A)),
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: () async {
                  final hasGoals =
                      (double.tryParse(saleController.text) ?? 0) > 0 ||
                          (double.tryParse(expenseController.text) ?? 0) > 0 ||
                          (double.tryParse(savingController.text) ?? 0) > 0;
                  if (hasGoals) await _requestGoalNotificationPermission();

                  await provider.updateDailyGoals(
                    sale: double.tryParse(saleController.text) ?? 0,
                    expense: double.tryParse(expenseController.text) ?? 0,
                    saving: double.tryParse(savingController.text) ?? 0,
                    period: selectedPeriod,
                    customStart:
                        selectedPeriod == 'custom' ? customStart : null,
                    customEnd: selectedPeriod == 'custom' ? customEnd : null,
                  );
                  if (context.mounted) Navigator.pop(context);
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF0FA34E),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                ),
                child: Text(t['saveGoals'] ?? 'Save Business Goals',
                    style: const TextStyle(fontWeight: FontWeight.bold)),
              ),
            ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  Widget buildGoalField(String label, TextEditingController controller,
      String symbol, Color color) {
    return TextField(
      controller: controller,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      decoration: InputDecoration(
        labelText: label,
        prefixText: '$symbol ',
        prefixStyle: TextStyle(color: color, fontWeight: FontWeight.bold),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
        focusedBorder: OutlineInputBorder(
            borderSide: BorderSide(color: color, width: 2),
            borderRadius: BorderRadius.circular(12)),
      ),
    );
  }
}

class StockForm extends StatefulWidget {
  final StockItem? editingItem;

  const StockForm({super.key, this.editingItem});

  @override
  State<StockForm> createState() => _StockFormState();
}

class _StockFormState extends State<StockForm> {
  late TextEditingController nameController;
  late TextEditingController quantityController;
  late TextEditingController buyingPriceController;
  late TextEditingController sellingPriceController;
  late TextEditingController lowStockController;
  late TextEditingController expectedSalesController;
  late TextEditingController totalBuyingCostController;
  String selectedMode = 'countable';

  @override
  void initState() {
    super.initState();
    nameController =
        TextEditingController(text: widget.editingItem?.name ?? '');
    quantityController = TextEditingController(
        text: widget.editingItem?.quantity.toString() ?? '');
    buyingPriceController = TextEditingController(
        text: widget.editingItem?.buyingPrice.toString() ?? '');
    sellingPriceController = TextEditingController(
        text: widget.editingItem?.sellingPrice.toString() ?? '');
    lowStockController = TextEditingController(
        text: widget.editingItem?.lowStockLimit?.toString() ?? '');
    expectedSalesController = TextEditingController(
        text: widget.editingItem?.expectedTotalSales?.toString() ?? '');
    totalBuyingCostController = TextEditingController(
        text: widget.editingItem?.totalBuyingCost?.toString() ?? '');

    selectedMode = widget.editingItem?.mode ?? 'countable';
  }

  @override
  void dispose() {
    nameController.dispose();
    quantityController.dispose();
    buyingPriceController.dispose();
    sellingPriceController.dispose();
    lowStockController.dispose();
    expectedSalesController.dispose();
    totalBuyingCostController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;
    final symbol = provider.getCurrencySymbol();

    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    '${widget.editingItem != null ? (t['edit'] ?? 'Edit') : (t['add'] ?? 'Add')} ${t['stock'] ?? 'Stock'}',
                    softWrap: true,
                    style: const TextStyle(
                        fontSize: 24, fontWeight: FontWeight.bold),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const SizedBox(height: 24),
            Text(t['stockMode'] ?? 'Stock Mode',
                style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            SegmentedButton<String>(
              segments: [
                ButtonSegment(
                    value: 'countable',
                    label: Text(t['countable'] ?? 'Countable'),
                    icon: const Icon(Icons.inventory_2)),
                ButtonSegment(
                    value: 'target',
                    label: Text(t['targetMode'] ?? 'Target'),
                    icon: const Icon(Icons.track_changes)),
              ],
              selected: {selectedMode},
              onSelectionChanged: (newSelection) {
                setState(() {
                  selectedMode = newSelection.first;
                });
              },
            ),
            const SizedBox(height: 24),
            buildTextField(t['itemName'] ?? 'Item Name', nameController,
                required: true),
            const SizedBox(height: 16),
            if (selectedMode == 'countable') ...[
              buildTextField(t['quantity'] ?? 'Quantity', quantityController,
                  keyboardType: TextInputType.number, required: true),
              const SizedBox(height: 16), // Line 1910
              buildTextField(
                  '${t['unitBuyingPriceFull'] ?? 'Unit Buying Price (per item)'} (${t['optional'] ?? 'Optional'})',
                  buyingPriceController,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  prefix: symbol),
              const SizedBox(height: 16), // Line 1913
              buildTextField(
                  '${t['unitSellingPriceFull'] ?? 'Unit Selling Price (per item)'} (${t['optional'] ?? 'Optional'})',
                  sellingPriceController,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  prefix: symbol),
              const SizedBox(height: 16),
              buildTextField(
                  '${t['lowStockLimit'] ?? 'Low Stock Limit'} (${t['optional'] ?? 'Optional'})',
                  lowStockController,
                  keyboardType: TextInputType.number),
            ] else ...[
              buildTextField(
                  t['totalBuyingCostLump'] ?? 'Total Buying Cost (lump sum)',
                  totalBuyingCostController,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  prefix: symbol),
              const SizedBox(height: 16), // Line 1921
              buildTextField(
                  t['expectedTotalSalesTarget'] ??
                      'Expected Total Sales (target)',
                  expectedSalesController,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  prefix: symbol),
            ],
            const SizedBox(height: 24),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.pop(context),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12)),
                    ),
                    child: Text(t['cancel'] ?? 'Cancel'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton(
                    onPressed: () async {
                      if (nameController.text.isNotEmpty) {
                        final quantity =
                            int.tryParse(quantityController.text) ?? 0;
                        final buyingPrice =
                            double.tryParse(buyingPriceController.text) ?? 0.0;
                        final sellingPrice =
                            double.tryParse(sellingPriceController.text) ?? 0.0;

                        final lowLimit = int.tryParse(lowStockController.text);
                        final expSales =
                            double.tryParse(expectedSalesController.text);
                        final totalBuy =
                            double.tryParse(totalBuyingCostController.text);

                        if (quantity >= 0 || selectedMode == 'target') {
                          try {
                            if (widget.editingItem != null) {
                              await provider.updateStockItem(
                                id: widget.editingItem!.id,
                                name: nameController.text,
                                quantity: quantity,
                                buyingPrice: buyingPrice,
                                sellingPrice: sellingPrice,
                                mode: selectedMode,
                                lowStockLimit: lowLimit,
                                expectedTotalSales: expSales,
                                totalBuyingCost: totalBuy,
                              );
                            } else {
                              await provider.addStockItem(
                                name: nameController.text,
                                quantity: quantity,
                                buyingPrice: buyingPrice,
                                sellingPrice: sellingPrice,
                                mode: selectedMode,
                                lowStockLimit: lowLimit,
                                expectedTotalSales: expSales,
                                totalBuyingCost: totalBuy,
                              );
                            }
                            if (context.mounted) Navigator.pop(context);
                          } catch (e) {
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                    content: Text('Error: ${e.toString()}')),
                              );
                            }
                          }
                        }
                      }
                    },
                    style: ElevatedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12)),
                      backgroundColor: const Color(0xFF0FA34E),
                      foregroundColor: Colors.white,
                    ),
                    child: Text(widget.editingItem != null
                        ? (t['update'] ?? 'Update')
                        : (t['add'] ?? 'Add')),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget buildTextField(
    String label,
    TextEditingController controller, {
    TextInputType? keyboardType,
    String? prefix,
    bool required = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        TextField(
          controller: controller,
          keyboardType: keyboardType,
          decoration: InputDecoration(
            prefixText: prefix,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          ),
        ),
      ],
    );
  }
}

class _IncomeSparkPainter extends CustomPainter {
  final List<double> values;
  final Color color;

  _IncomeSparkPainter(this.values, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    if (values.length < 2) return;
    final maxV = values.reduce((a, b) => a > b ? a : b);
    if (maxV <= 0) return;
    final path = Path();
    for (var i = 0; i < values.length; i++) {
      final x = size.width * i / (values.length - 1);
      final y = size.height -
          (size.height * 0.82 * (values[i] / maxV)) -
          size.height * 0.09;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _IncomeSparkPainter oldDelegate) =>
      oldDelegate.values != values || oldDelegate.color != color;
}

class _DashedRoundedRectPainter extends CustomPainter {
  final Color color;
  final double radius;
  final double strokeWidth;

  _DashedRoundedRectPainter({
    required this.color,
    required this.radius,
    this.strokeWidth = 1.5,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(
        rect.deflate(strokeWidth / 2), Radius.circular(radius));
    final path = Path()..addRRect(rrect);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    for (final metric in path.computeMetrics()) {
      double start = 0;
      while (start < metric.length) {
        final next = start + 5;
        canvas.drawPath(metric.extractPath(start, next), paint);
        start = next + 4;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedRoundedRectPainter oldDelegate) =>
      oldDelegate.color != color;
}

class DailyMoneySummary extends StatelessWidget {
  final double income;
  final double expenses;
  final double savings;
  final EdgeInsetsGeometry margin;

  const DailyMoneySummary({
    super.key,
    required this.income,
    required this.expenses,
    required this.savings,
    this.margin = const EdgeInsets.only(bottom: 20),
  });

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? BigPlay.lime : BigPlay.limeDeep;
    final danger = isDark ? BigPlay.danger : BigPlay.dangerDeep;
    final teal = isDark ? BigPlay.teal : BigPlay.tealDeep;
    final surface = isDark ? BigPlay.darkSurface : BigPlay.lightSurface;
    final lineColor = isDark ? BigPlay.darkLine : BigPlay.lightLine;
    final ink = isDark ? BigPlay.darkInk : BigPlay.lightInk;
    final muted = isDark ? BigPlay.darkMuted : BigPlay.lightMuted;
    final chipBg = isDark ? const Color(0xFF1D2420) : const Color(0xFFEDF0EA);

    // Last 7 days of money-in for the sparkline + yesterday comparison.
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final List<double> weekIncome = [];
    for (var i = 6; i >= 0; i--) {
      final day = today.subtract(Duration(days: i));
      weekIncome.add(provider.transactions
          .where((tx) =>
              tx.type == 'sale' &&
              tx.date.year == day.year &&
              tx.date.month == day.month &&
              tx.date.day == day.day)
          .fold(0.0, (sum, tx) => sum + tx.amount));
    }
    final yesterdayIncome =
        weekIncome.length >= 2 ? weekIncome[weekIncome.length - 2] : 0.0;
    final int? trendPct = yesterdayIncome > 0 && income > 0
        ? (((income - yesterdayIncome) / yesterdayIncome) * 100).round()
        : null;

    Widget? trendChip;
    if (trendPct != null) {
      final up = trendPct >= 0;
      final c = up ? accent : danger;
      trendChip = Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: c.withValues(alpha: isDark ? 0.16 : 0.12),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
                up
                    ? Icons.trending_up_rounded
                    : Icons.trending_down_rounded,
                size: 12,
                color: c),
            const SizedBox(width: 3),
            Text(
              '${up ? '+' : ''}$trendPct% ${t['vsYesterday'] ?? 'vs yesterday'}',
              style: TextStyle(
                  fontSize: 10, fontWeight: FontWeight.w800, color: c),
            ),
          ],
        ),
      );
    }

    Widget dotChip(String label, double amount, Color dotColor) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: chipBg,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 6,
              height: 6,
              decoration:
                  BoxDecoration(color: dotColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                '$label · ${provider.formatCurrency(amount)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: ink),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      margin: margin,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: lineColor),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.32 : 0.08),
            blurRadius: 18,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            t['cashInToday'] ?? 'CASH IN · TODAY',
            style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w800,
                letterSpacing: 1.2,
                color: accent),
          ),
          const SizedBox(height: 6),
          Text(
            provider.formatCurrency(income),
            style: TextStyle(
                fontSize: 44,
                fontWeight: FontWeight.w800,
                letterSpacing: -1.5,
                height: 1.05,
                color: accent),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              if (trendChip != null) ...[
                trendChip,
                const SizedBox(width: 10),
              ],
              Expanded(
                child: SizedBox(
                  height: 30,
                  child: CustomPaint(
                    painter: _IncomeSparkPainter(weekIncome, accent),
                    size: Size.infinite,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              dotChip(t['totalExpenses'] ?? 'Expenses', expenses, danger),
              dotChip(t['savings'] ?? 'Savings', savings, teal),
            ],
          ),
        ],
      ),
    );
  }
}

class TransactionList extends StatelessWidget {
  final List<Transaction> transactions;
  final Function(Transaction) onEdit;
  final Future<void> Function(String) onDelete;

  const TransactionList({
    super.key,
    required this.transactions,
    required this.onEdit,
    required this.onDelete,
  });

  Widget _sectionChip(BuildContext context, String text, Color color) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark ? 0.18 : 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(
            fontSize: 8.5, fontWeight: FontWeight.w800, color: color),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<AppProvider>(context);
    final t = provider.translations;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? BigPlay.lime : BigPlay.limeDeep;
    final danger = isDark ? BigPlay.danger : BigPlay.dangerDeep;
    final teal = isDark ? BigPlay.teal : BigPlay.tealDeep;
    final surface = isDark ? BigPlay.darkSurface : BigPlay.lightSurface;
    final lineColor = isDark ? BigPlay.darkLine : BigPlay.lightLine;
    final ink = isDark ? BigPlay.darkInk : BigPlay.lightInk;
    final muted = isDark ? BigPlay.darkMuted : BigPlay.lightMuted;

    Color typeColor(String type) => type == 'sale'
        ? accent
        : type == 'savings'
            ? teal
            : (type == 'transfer' ? muted : danger);
    IconData typeIcon(String type) => type == 'savings'
        ? Icons.savings_rounded
        : (type == 'sale'
            ? Icons.trending_up_rounded
            : Icons.trending_down_rounded);

    final manualTxs =
        transactions.where((t) => t.sourceTransactionId == null).toList();
    final autoTxs =
        transactions.where((t) => t.sourceTransactionId != null).toList();

    if (transactions.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(48),
        decoration: BoxDecoration(
          color: surface,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: lineColor),
        ),
        child: Column(
          children: [
            Icon(Icons.receipt_long_rounded,
                size: 72, color: muted.withValues(alpha: 0.5)),
            const SizedBox(height: 16),
            Text(
              t['noTransactions'] ?? 'No Transactions',
              style: TextStyle(
                  fontSize: 17, fontWeight: FontWeight.w800, color: ink),
            ),
            const SizedBox(height: 8),
            Text(
              t['noTransactionsDesc'] ?? 'Your transactions will appear here',
              textAlign: TextAlign.center,
              style: TextStyle(color: muted, fontSize: 12),
            ),
          ],
        ),
      );
    }

    Widget tile(Transaction tx, {IconData? icon}) => Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: typeColor(tx.type).withValues(alpha: isDark ? 0.16 : 0.12),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(icon ?? typeIcon(tx.type),
              color: typeColor(tx.type), size: 20),
        );

    Widget cashRow(Transaction tx) {
      final color = typeColor(tx.type);
      return ListTile(
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        leading: tile(tx),
        title: Row(
          children: [
            Flexible(
              child: Text(
                tx.description,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontWeight: FontWeight.w800, fontSize: 13.5, color: ink),
              ),
            ),
            const SizedBox(width: 6),
            _sectionChip(context, 'CASH', accent),
          ],
        ),
        subtitle: Text(
          DateFormat.jm().format(tx.date),
          style: TextStyle(fontSize: 11, color: muted),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              provider.formatCurrency(tx.amount),
              style: TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 14,
                  letterSpacing: -0.3,
                  color: color),
            ),
            _buildActionMenu(context, tx, t),
          ],
        ),
      );
    }

    Widget mpesaRow(Transaction tx) {
      final bool isWithdrawal = tx.category == 'withdrawal' ||
          tx.description.toLowerCase().contains('withdraw');
      final color = typeColor(tx.type);
      final bool isIncomeLike = tx.type == 'sale' || tx.type == 'savings';
      final IconData icon = (isIncomeLike || isWithdrawal)
          ? Icons.trending_up_rounded
          : Icons.trending_down_rounded;

      return ListTile(
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        leading: tile(tx, icon: icon),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Flexible(
                  child: MpesaRichText(
                    text: tx.description,
                    highlightColor: color,
                    style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 12.5,
                        height: 1.25),
                  ),
                ),
                const SizedBox(width: 6),
                _sectionChip(context, 'M-PESA', teal),
              ],
            ),
            const SizedBox(height: 3),
            Text(
              '${tx.type == 'sale' ? (t['received'] ?? 'Received') : (tx.type == 'savings' ? (t['deposited'] ?? 'Deposited') : (tx.type == 'transfer' ? (t['moved'] ?? 'Moved') : (t['sent'] ?? 'Sent')))} '
              '${provider.formatCurrency(tx.amount)}'
              '${tx.balance != null ? " · Bal ${provider.formatCurrency(tx.balance!)}" : ""}',
              style: TextStyle(fontSize: 10.5, color: muted),
            ),
          ],
        ),
        trailing: _buildActionMenu(context, tx, t, isMpesa: true),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: lineColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    t['allTransactions'] ?? 'All Transactions',
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.3,
                        color: ink),
                  ),
                ),
                Text(
                  '${transactions.length} ${t['total'] ?? 'total'}',
                  style: TextStyle(
                      color: muted,
                      fontSize: 11,
                      fontWeight: FontWeight.w600),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: lineColor),
          if (manualTxs.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
              child: Row(
                children: [
                  _sectionChip(context, 'CASH', accent),
                  const SizedBox(width: 6),
                  Text(
                    t['manualEntrySection'] ?? 'Manual Entries',
                    style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 12,
                        color: muted),
                  ),
                ],
              ),
            ),
            ...manualTxs.map(cashRow),
          ],
          if (manualTxs.isNotEmpty && autoTxs.isNotEmpty)
            Divider(height: 1, color: lineColor),
          if (autoTxs.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
              child: Row(
                children: [
                  _sectionChip(context, 'M-PESA', teal),
                  const SizedBox(width: 6),
                  Text(
                    t['mpesaSection'] ?? 'M-Pesa Transactions',
                    style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 12,
                        color: muted),
                  ),
                ],
              ),
            ),
            ...autoTxs.map(mpesaRow),
          ],
        ],
      ),
    );
  }

  Widget _buildActionMenu(
      BuildContext context, Transaction transaction, Map<String, String> t,
      {bool isMpesa = false}) {
    return PopupMenuButton(
      icon: const Icon(Icons.more_vert, size: 20),
      itemBuilder: (context) => [
        PopupMenuItem(
          child:
              Text(isMpesa ? (t['update'] ?? 'Update') : (t['edit'] ?? 'Edit')),
          onTap: () {
            if (!context.mounted) return;
            final parentContext = context;
            Future.delayed(Duration.zero, () {
              if (!parentContext.mounted) return;
              onEdit(transaction);
            });
          },
        ),
        PopupMenuItem(
          child: Text(t['delete'] ?? 'Delete'),
          onTap: () async {
            if (!context.mounted) return;
            try {
              await Future.delayed(Duration.zero);
              if (!context.mounted) return;
              await onDelete(transaction.id);
            } catch (e) {
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Delete failed: $e')),
                );
              }
            }
          },
        ),
      ],
    );
  }
}


//haloo haloo this is the end it is finished
