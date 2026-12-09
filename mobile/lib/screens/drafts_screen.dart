import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../providers/task_provider.dart';
import '../widgets/melbel_ui.dart';
import '../widgets/melbel_context_scene.dart';
import 'main_shell_screen.dart';

class DraftSavedScreen extends StatelessWidget {
  const DraftSavedScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final savedOnline = task.draft != null && task.apiError == null;
    final saved = savedOnline || task.draftPersisted;
    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: true,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: const MelbelAppBar(
          title: 'Bản nháp',
          showBack: true,
          showAccountAction: false,
          showTitleRays: false,
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: MelbelLayout.pageInsets(context,
                top: MelbelMetrics.pageTop, bottom: 28),
            children: [
              Row(
                children: [
                  const MelbelContextScene(
                    art: MelbelContextArt.inbox,
                    expression: CatExpression.sleepy,
                    width: 110,
                    height: 110,
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          saved ? 'Đã lưu bản nháp' : 'Bản nháp đang mở',
                          style: textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: palette.onSurface,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          savedOnline
                              ? 'Đã lưu trên máy chủ · Chưa xếp lịch.'
                              : task.draftPersisted
                                  ? 'Đã lưu trên thiết bị · Chưa xếp lịch.'
                                  : 'Chưa xác nhận lưu · Quay lại sửa tiếp.',
                          style: textTheme.bodySmall?.copyWith(
                            color: palette.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              const MelbelFlatDivider(),
              MelbelFlatRow(
                icon: Icons.edit_note_rounded,
                iconColor: palette.accentInk,
                title: 'Công việc',
                subtitle: task.title.isEmpty ? 'Chưa đặt tên' : task.title,
              ),
              const MelbelFlatDivider(indent: 36),
              MelbelFlatRow(
                icon: Icons.flag_outlined,
                iconColor: palette.onSurfaceVariant,
                title: 'Hạn chót',
                subtitle: task.formatDeadline(task.deadline),
              ),
              const MelbelFlatDivider(),
              const SizedBox(height: MelbelMetrics.sectionGap),
              PrimaryCta(
                  label: 'Làm tiếp việc này',
                  icon: Icons.edit_note_rounded,
                  onPressed: () => Navigator.pop(context)),
              const SizedBox(height: 10),
              SecondaryCta(
                  label: 'Về trang chủ',
                  icon: Icons.home_outlined,
                  onPressed: () => MainShellScreen.returnHome(context)),
              if (!task.planLocked) ...[
                const SizedBox(height: 6),
                Center(
                  child: TextButton.icon(
                    onPressed: task.isApiBusy
                        ? null
                        : () async {
                            try {
                              await task.deleteCurrentDraft();
                              if (!context.mounted) return;
                              MainShellScreen.returnHome(context);
                            } catch (error) {
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text('$error')),
                              );
                            }
                          },
                    icon: const Icon(Icons.delete_outline_rounded),
                    label: const Text('Xóa bản nháp'),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
