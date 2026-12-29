import 'package:flutter/widgets.dart';

/// 只有真正回到前台时才允许主动弹出系统身份验证。
bool lifecycleAllowsAuthentication(AppLifecycleState state) =>
    state == AppLifecycleState.resumed;

/// `inactive` 也会在 Face ID / 指纹面板和控制中心出现，不能因此打断认证。
/// 一旦进入隐藏、暂停或销毁阶段则必须立即回到锁定状态。
bool lifecycleRequiresLock(AppLifecycleState state) =>
    state == AppLifecycleState.hidden ||
    state == AppLifecycleState.paused ||
    state == AppLifecycleState.detached;
