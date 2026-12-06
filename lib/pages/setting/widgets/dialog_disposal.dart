import 'package:material_ui/material_ui.dart';

/// 对话框默认退出过渡的时长，与 Material 的 `_kDialogExitDuration` 一致。
const Duration dialogExitDuration = Duration(milliseconds: 300);

/// 等对话框的退场动画走完，再销毁它用过的 [TextEditingController]。
///
/// `showDialog` 在 `Navigator.pop` 的那一刻就返回，可对话框的退出过渡还在跑：
/// 树里仍挂着那个 `TextField`，它会在下一帧重建并读控制器。此时销毁控制器就是
/// 「A TextEditingController was used after being disposed」——错误发生在页面已经
/// 走远之后，堆栈指向 widget 库，看不出是谁的错。
///
/// 对话框已经 pop 掉，所以真实设备上这条只在 debug 断言里出现；widget 测试的
/// 可控时钟才让它稳定复现。无论哪种，销毁一个还有持有者的控制器都是错的。
Future<void> disposeAfterDialogExit(TextEditingController controller) async {
  await Future<void>.delayed(dialogExitDuration);
  controller.dispose();
}

/// 一次等完退场动画后销毁多个控制器（同一对话框里的多个输入框）。
Future<void> disposeAllAfterDialogExit(
  Iterable<TextEditingController> controllers,
) async {
  await Future<void>.delayed(dialogExitDuration);
  for (final controller in controllers) {
    controller.dispose();
  }
}
