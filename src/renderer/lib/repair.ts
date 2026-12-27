import type { ActionResult, AppStatus } from '../../shared/types';
import type { ConfirmOptions } from '../components/Common';

export async function repairApp(
  app: AppStatus,
  confirm: (options: ConfirmOptions) => Promise<boolean>,
  run: (action: string, payload?: Record<string, unknown>) => Promise<ActionResult>,
): Promise<ActionResult> {
  if (!app.installed) {
    await window.aiguard.openAppDownload(app.key);
    return { ok: true, message: `已打开 ${app.name} 官方下载页` };
  }
  const needsAlignment = app.checks.some(item => (item.name === '系统时区' && item.status === 'FAIL') || item.name === '自动时区');
  let alignSystem = false;
  if (needsAlignment) {
    alignSystem = await confirm({
      title: `修复 ${app.name} 启动环境`,
      message: '将先检查 Clash 代理入口连接。系统时区不一致时，还会备份原设置、关闭自动时区并请求管理员权限对齐时区与区域；完成后再执行一次体检。',
      confirmLabel: '继续修复',
    });
    if (!alignSystem) return { ok: false, message: '已取消修复' };
  }
  return run('repair', { app: app.key, alignSystem });
}
