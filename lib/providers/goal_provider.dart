import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'dart:convert';
import 'dart:async';
import '../models/goal.dart';
import '../models/transaction.dart';
import '../services/firestore_goal_service.dart';

/// Why a contribution change was refused. Codes, not sentences, so the screen
/// can show them in the user's language.
class GoalError {
  static const notFound = 'notFound';
  static const amount = 'amount';
  static const overRelease = 'overRelease';
  static const overReleaseAccount = 'overReleaseAccount';
}

class GoalProvider with ChangeNotifier {
  List<Goal> _goals = [];
  bool _isLoading = false;
  StreamSubscription<List<Goal>>? _firestoreSubscription;
  bool _hasMergedLocalIntoFirestore = false;

  /// Ids deleted on this device that a cloud snapshot may still contain. A
  /// snapshot can arrive before a delete reaches the cache; without this the
  /// item flashed back onto the screen, and "Clear all" looked like it
  /// needed a second tap.
  final Set<String> _deletedIds = {};

  List<Goal> _withoutPendingDeletes(List<Goal> remote) {
    if (_deletedIds.isEmpty) return remote;
    final remoteIds = remote.map((x) => x.id).toSet();
    // Gone from the snapshot means the delete has landed; stop tracking it.
    _deletedIds.retainWhere(remoteIds.contains);
    return remote.where((x) => !_deletedIds.contains(x.id)).toList();
  }
  final FirestoreGoalService _firestore = FirestoreGoalService();

  List<Goal> get goals => _goals;
  bool get isLoading => _isLoading;

  /// Goals still being saved for (purchased ones no longer reserve money).
  List<Goal> get activeGoals =>
      _goals.where((g) => g.status == GoalStatus.active).toList();

  List<Goal> get purchasedGoals =>
      _goals.where((g) => g.status == GoalStatus.purchased).toList();

  /// Goals that have reached their target but haven't been bought yet.
  List<Goal> get readyToPurchase =>
      activeGoals.where((g) => g.isCompleted).toList();

  /// Total money currently reserved across ACTIVE goals (the "reserved pot").
  /// Money you still own but have committed to goals, so it's kept out of
  /// your available total — never counted as income or spending.
  double get totalReserved =>
      activeGoals.fold<double>(0, (sum, g) => sum + g.currentAmount);

  /// Reserved money broken down by the account it was reserved from, so each
  /// account can show Balance / Reserved / Available.
  Map<AccountType, double> get reservedByAccount {
    final totals = <AccountType, double>{
      AccountType.cash: 0,
      AccountType.mobileMoney: 0,
      AccountType.bank: 0,
    };
    for (final goal in activeGoals) {
      goal.reservedByAccount.forEach((account, amount) {
        totals[account] = (totals[account] ?? 0) + amount;
      });
    }
    return totals;
  }

  double reservedFor(AccountType account) => reservedByAccount[account] ?? 0;

  /// Reserve money from a specific account for a goal.
  void addContribution(
    String goalId, {
    required double amount,
    required AccountType account,
    String note = '',
  }) {
    final index = _goals.indexWhere((g) => g.id == goalId);
    if (index == -1 || amount <= 0) return;

    final contribution = GoalContribution(
      id: 'c_${DateTime.now().millisecondsSinceEpoch}',
      amount: amount,
      date: DateTime.now(),
      account: account,
      note: note,
    );

    _persist(index, [..._goals[index].contributions, contribution]);
  }

  /// Return part of a goal's reserved money to the available balance.
  /// Releases are taken from the accounts holding the most first, so each
  /// account's reserved figure stays accurate.
  void releaseAmount(
    String goalId, {
    required double amount,
    String note = '',
  }) {
    final index = _goals.indexWhere((g) => g.id == goalId);
    if (index == -1 || amount <= 0) return;

    final goal = _goals[index];
    var remaining = amount > goal.currentAmount ? goal.currentAmount : amount;
    if (remaining <= 0) return;

    final byAccount = goal.reservedByAccount.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));

    final releases = <GoalContribution>[];
    final stamp = DateTime.now().millisecondsSinceEpoch;
    var i = 0;
    for (final entry in byAccount) {
      if (remaining <= 0) break;
      final take = remaining < entry.value ? remaining : entry.value;
      releases.add(GoalContribution(
        id: 'r_${stamp}_${i++}',
        amount: take,
        date: DateTime.now(),
        account: entry.key,
        note: note,
        isRelease: true,
      ));
      remaining -= take;
    }

    _persist(index, [...goal.contributions, ...releases]);
  }

  /// Correct one reserve/release entry (wrong amount, account or note).
  /// Returns an error message instead of saving when the change would make
  /// the goal's reserved total negative, or null on success.
  String? updateContribution(String goalId, GoalContribution updated) {
    final index = _goals.indexWhere((g) => g.id == goalId);
    if (index == -1) return GoalError.notFound;
    if (updated.amount <= 0) return GoalError.amount;

    final list = _goals[index]
        .contributions
        .map((c) => c.id == updated.id ? updated : c)
        .toList();
    final error = _checkReservedNotNegative(list);
    if (error != null) return error;

    _persist(index, list);
    return null;
  }

  /// Remove one reserve/release entry entirely (e.g. added by mistake).
  /// Same safety rule as [updateContribution].
  String? removeContribution(String goalId, String contributionId) {
    final index = _goals.indexWhere((g) => g.id == goalId);
    if (index == -1) return GoalError.notFound;

    final list = _goals[index]
        .contributions
        .where((c) => c.id != contributionId)
        .toList();
    final error = _checkReservedNotNegative(list);
    if (error != null) return error;

    _persist(index, list);
    return null;
  }

  /// Releases can never exceed what was reserved — overall or per account —
  /// otherwise the goal would "owe" money and account figures go wrong.
  String? _checkReservedNotNegative(List<GoalContribution> list) {
    final total = list.fold<double>(0, (s, c) => s + c.signedAmount);
    if (total < -0.001) {
      return GoalError.overRelease;
    }
    final byAccount = <AccountType, double>{};
    for (final c in list) {
      byAccount[c.account] = (byAccount[c.account] ?? 0) + c.signedAmount;
    }
    if (byAccount.values.any((v) => v < -0.001)) {
      return GoalError.overReleaseAccount;
    }
    return null;
  }

  /// Return everything reserved for this goal to the available balance.
  void releaseAll(String goalId, {String note = ''}) {
    final goal = _goals.firstWhere(
      (g) => g.id == goalId,
      orElse: () => throw StateError('Goal not found'),
    );
    releaseAmount(goalId, amount: goal.currentAmount, note: note);
  }

  /// Mark a goal as bought. The goal record is KEPT (history/achievement);
  /// it simply stops reserving money, because the reserved amount has now
  /// become a real expense recorded by the caller.
  ///
  /// [actualAmount] is the real total paid across all [transactionIds] (a
  /// purchase is often split between accounts), and is what the goal is
  /// shown as completed at.
  void markPurchased(
    String goalId, {
    required double actualAmount,
    List<String> transactionIds = const [],
  }) {
    final index = _goals.indexWhere((g) => g.id == goalId);
    if (index == -1) return;

    final goal = _goals[index];
    final updated = goal.copyWith(
      status: GoalStatus.purchased,
      purchasedAmount: actualAmount,
      purchasedDate: DateTime.now(),
      purchaseTransactionIds: transactionIds,
    );

    _goals[index] = updated;
    _saveGoals();
    notifyListeners();
    _syncGoal(updated, 'purchase');
  }

  /// Reverse a purchase: the goal becomes active again and its contributions
  /// reserve money once more. Any expense the app created is deleted by the
  /// caller (a linked pre-existing expense is simply unlinked and kept).
  void undoPurchase(String goalId) {
    final index = _goals.indexWhere((g) => g.id == goalId);
    if (index == -1) return;

    final goal = _goals[index];
    final reopened = Goal(
      id: goal.id,
      name: goal.name,
      iconKey: goal.iconKey,
      targetAmount: goal.targetAmount,
      targetDate: goal.targetDate,
      createdAt: goal.createdAt,
      contributions: goal.contributions,
      status: GoalStatus.active,
      priceChanges: goal.priceChanges,
      // Purchase details intentionally dropped.
    );

    _goals[index] = reopened;
    _saveGoals();
    notifyListeners();
    _syncGoal(reopened, 'undo purchase');
  }

  /// The user found the real price (in a shop, online) and it differs from
  /// what they planned. The target follows the real price, so a cheaper item
  /// can become "ready to buy" straight away and a dearer one shows how much
  /// more is needed. The change is kept as history, never overwritten.
  void updatePrice(String goalId, double newPrice) {
    final index = _goals.indexWhere((g) => g.id == goalId);
    if (index == -1 || newPrice <= 0) return;

    final goal = _goals[index];
    if (newPrice == goal.targetAmount) return;

    final updated = goal.copyWith(
      targetAmount: newPrice,
      priceChanges: [
        ...goal.priceChanges,
        GoalPriceChange(
            from: goal.targetAmount, to: newPrice, date: DateTime.now()),
      ],
    );

    _goals[index] = updated;
    _saveGoals();
    notifyListeners();
    _syncGoal(updated, 'price update');
  }

  void _persist(int index, List<GoalContribution> contributions) {
    final updated = _goals[index].copyWith(contributions: contributions);
    _goals[index] = updated;
    _saveGoals();
    notifyListeners();
    _syncGoal(updated, 'contribution');
  }

  void _syncGoal(Goal goal, String label) {
    final user = FirebaseAuth.instance.currentUser;
    if (user != null) {
      _firestore.upsertGoal(user.uid, goal).catchError((e) {
        if (kDebugMode) {
          debugPrint('Firestore goal $label save failed: $e');
        }
      });
    }
  }

  GoalProvider() {
    _configureForCurrentUser();
    FirebaseAuth.instance.authStateChanges().listen((_) {
      _configureForCurrentUser();
    });
  }

  String _storageKey() {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return 'goals_guest';
    return 'goals_${user.uid}';
  }

  Future<List<Goal>> _loadGoalsFromPrefs(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final goalsJson = prefs.getString(key);
      if (goalsJson == null) return [];

      final List<dynamic> decoded = json.decode(goalsJson);
      final goals = decoded.map((json) => Goal.fromJson(json)).toList();
      goals.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return goals;
    } catch (e) {
      return [];
    }
  }

  Future<void> _saveGoalsToPrefs(String key, List<Goal> goals) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final goalsJson = json.encode(
        goals.map((g) => g.toJson()).toList(),
      );
      await prefs.setString(key, goalsJson);
    } catch (e) {
      // Ignore caching failures
    }
  }

  // Load goals from local storage (per user)
  Future<void> _loadGoals() async {
    _isLoading = true;
    notifyListeners();

    try {
      final key = _storageKey();
      _goals = await _loadGoalsFromPrefs(key);
    } catch (e) {
      // Error loading goals - will use empty list
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  // Save goals to local storage (per user)
  Future<void> _saveGoals() async {
    final key = _storageKey();
    await _saveGoalsToPrefs(key, _goals);
  }

  Future<void> _configureForCurrentUser() async {
    await _firestoreSubscription?.cancel();
    _firestoreSubscription = null;
    _hasMergedLocalIntoFirestore = false;

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      await _loadGoals();
      return;
    }

    final userKey = 'goals_${user.uid}';
    final local = await _loadGoalsFromPrefs(userKey);
    _goals = local;
    _isLoading = true;
    notifyListeners();

    _firestoreSubscription = _firestore.watchGoals(user.uid).listen(
      (remoteGoals) async {
        if (!_hasMergedLocalIntoFirestore) {
          _hasMergedLocalIntoFirestore = true;
          try {
            final remoteIds = remoteGoals.map((g) => g.id).toSet();
            for (final g in local) {
              // Never re-upload a goal the user deleted meanwhile.
              if (!remoteIds.contains(g.id) && !_deletedIds.contains(g.id)) {
                await _firestore.upsertGoal(user.uid, g);
              }
            }
          } catch (e) {
            // Ignore migration errors; local cache remains
          }
        }

        _goals = _withoutPendingDeletes(remoteGoals);
        _goals.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        _isLoading = false;
        notifyListeners();

        await _saveGoalsToPrefs(userKey, _goals);
      },
      onError: (_) {
        _isLoading = false;
        notifyListeners();
      },
    );
  }

  void addGoal(Goal goal) {
    _goals.add(goal);
    _goals.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    _saveGoals();
    notifyListeners();

    final user = FirebaseAuth.instance.currentUser;
    if (user != null) {
      _firestore.upsertGoal(user.uid, goal).catchError((e) {
        if (kDebugMode) {
          debugPrint('Firestore goal save failed: $e');
        }
      });
    }
  }

  void updateGoal(Goal goal) {
    final index = _goals.indexWhere((g) => g.id == goal.id);
    if (index != -1) {
      _goals[index] = goal;
      _goals.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      _saveGoals();
      notifyListeners();

      final user = FirebaseAuth.instance.currentUser;
      if (user != null) {
        _firestore.upsertGoal(user.uid, goal).catchError((e) {
          if (kDebugMode) {
            debugPrint('Firestore goal update failed: $e');
          }
        });
      }
    }
  }

  /// Delete every goal at once. Clears the list first (so the UI updates and
  /// reserved money is released immediately), then deletes from the cloud
  /// using a snapshot of ids — never iterating the live list while modifying
  /// it, which throws "Concurrent modification" and leaves goals behind.
  Future<void> clearAllGoals() async {
    final ids = _goals.map((g) => g.id).toList(growable: false);

    // Send the cloud delete FIRST, before any await — a sync snapshot that
    // arrived in the gap used to put the goals back on screen.
    _deletedIds.addAll(ids);
    final user = FirebaseAuth.instance.currentUser;
    if (user != null && ids.isNotEmpty) {
      _firestore.deleteGoals(user.uid, ids).catchError((e) {
        if (kDebugMode) debugPrint('Firestore goal bulk delete failed: $e');
      });
    }

    _goals = [];
    notifyListeners();
    await _saveGoals();
  }

  void removeGoal(String id) {
    _deletedIds.add(id);
    _goals.removeWhere((g) => g.id == id);
    _saveGoals();
    notifyListeners();

    final user = FirebaseAuth.instance.currentUser;
    if (user != null) {
      _firestore.deleteGoal(user.uid, id).catchError((e) {
        if (kDebugMode) {
          debugPrint('Firestore goal delete failed: $e');
        }
      });
    }
  }

  /// Set a goal's reserved total directly by adding a balancing
  /// contribution/release. Kept for compatibility; prefer [addContribution]
  /// and [releaseAmount], which record the account the money came from.
  void updateGoalProgress(String id, double amount,
      {AccountType account = AccountType.cash}) {
    final index = _goals.indexWhere((g) => g.id == id);
    if (index == -1) return;

    final current = _goals[index].currentAmount;
    final delta = amount - current;
    if (delta == 0) return;

    if (delta > 0) {
      addContribution(id, amount: delta, account: account);
    } else {
      releaseAmount(id, amount: -delta);
    }
  }

  @override
  void dispose() {
    _firestoreSubscription?.cancel();
    super.dispose();
  }
}
