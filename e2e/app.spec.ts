import { expect, test, _electron as electron, type ElectronApplication, type Page } from '@playwright/test';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

let app: ElectronApplication;
let page: Page;
let home: string;

test.beforeEach(async ({}, testInfo) => {
  delete process.env.AIGUARD_TEST_ISSUES;
  if (testInfo.title.includes('阻断时')) process.env.AIGUARD_TEST_ISSUES = '1';
  home = fs.mkdtempSync(path.join(os.tmpdir(), 'aiguard-e2e-'));
  app = await electron.launch({ ...(process.env.AIGUARD_EXECUTABLE ? { executablePath: process.env.AIGUARD_EXECUTABLE, args: [] } : { args: ['.'] }), env: { ...process.env, AIGUARD_TEST_MODE: '1', AIGUARD_HOME: home, NODE_ENV: 'production' } });
  page = await app.firstWindow();
  await page.bringToFront();
  const userData = await app.evaluate(({ app: electronApp }) => electronApp.getPath('userData'));
  expect(userData.startsWith(home)).toBe(true);
  await page.getByRole('heading', { name: '启动台', exact: true }).waitFor();
});
test.afterEach(async () => {
  delete process.env.AIGUARD_TEST_ISSUES;
  await app.close();
  fs.rmSync(home, { recursive: true, force: true });
});

test('四个页面、主题切换和 Clash 入口保存可用', async ({}, testInfo) => {
  await expect(page.getByText('环境处于受控状态')).toBeVisible();
  await page.locator('.home-page .page-heading').getByRole('button', { name: '刷新状态', exact: true }).click({ force: true });
  await expect(page.getByRole('status')).toContainText('状态已刷新');
  await page.getByRole('button', { name: '检查更新', exact: true }).click({ force: true });
  await expect(page.getByRole('dialog', { name: '检查更新' })).toBeVisible();
  await expect(page.getByText('当前已经是最新版本')).toBeVisible();
  await page.getByRole('button', { name: '关闭更新窗口' }).click({ force: true });
  await expect(page.getByRole('dialog', { name: '检查更新' })).toHaveCount(0);
  await page.screenshot({ path: testInfo.outputPath('home-dark.png') });
  await page.getByRole('button', { name: '切换明暗主题' }).click({ force: true });
  await expect(page.locator('html')).toHaveAttribute('data-theme', 'light');
  await page.screenshot({ path: testInfo.outputPath('home-light.png') });
  await page.getByRole('button', { name: '环境体检', exact: true }).click({ force: true });
  await expect(page.locator('.doctor-card')).toHaveCount(2);
  await page.getByRole('button', { name: '防护设置', exact: true }).click({ force: true });
  await expect(page.getByRole('heading', { name: 'Clash 代理入口', exact: true })).toBeVisible();
  await expect(page.getByRole('switch', { name: '断线状态监测' })).toBeChecked();
  await page.getByRole('switch', { name: '断线状态监测' }).click({ force: true });
  await expect(page.getByRole('switch', { name: '断线状态监测' })).not.toBeChecked();
  await page.getByRole('textbox', { name: 'Clash 代理地址' }).fill('7897');
  await page.getByRole('button', { name: '保存并同步', exact: true }).click({ force: true });
  await expect(page.getByRole('status')).toContainText('Clash 代理入口已保存');
  expect(fs.existsSync(path.join(home, 'config.json'))).toBe(true);
  await page.screenshot({ path: testInfo.outputPath('shield-light.png') });
  await page.getByRole('button', { name: '运行日志', exact: true }).click({ force: true });
  await expect(page.getByRole('heading', { name: '运行日志', exact: true })).toBeVisible();
  await expect(page.getByText('还没有运行日志')).toBeVisible();
});

test('阻断时显示修复入口，修复完成后恢复启动按钮', async () => {
  await expect(page.getByRole('button', { name: '获取 Claude', exact: true })).toBeVisible();
  await expect(page.locator('.topbar-health')).toContainText('2 项阻断');
  await expect(page.locator('.app-card[data-app="claude"]')).toContainText('未安装 · 可选');
  await expect(page.locator('.app-card[data-app="claude"] .badge')).toHaveAttribute('data-tone', 'neutral');
  await expect(page.getByRole('button', { name: '一键修复 Codex', exact: true })).toBeVisible();
  await expect(page.getByRole('button', { name: '启动 Codex', exact: true })).toHaveCount(0);
  await page.getByRole('button', { name: '一键修复 Codex', exact: true }).click({ force: true });
  await page.getByRole('button', { name: '继续修复', exact: true }).click({ force: true });
  await expect(page.getByRole('status')).toContainText('修复完成');
  await expect(page.getByRole('button', { name: '启动 Codex', exact: true })).toBeVisible();
});

test('启动确认与窗口窄屏布局可用', async () => {
  await page.getByRole('button', { name: '启动 Claude', exact: true }).click({ force: true });
  await expect(page.getByRole('status')).toContainText('Claude 已使用 Clash 入口');
  await page.setViewportSize({ width: 760, height: 700 });
  await expect(page.locator('.app-grid')).toHaveCSS('grid-template-columns', /.+/);
  const layout = await page.evaluate(() => {
    const width = document.documentElement.clientWidth;
    const offenders = Array.from(document.querySelectorAll<HTMLElement>('body *')).flatMap(element => {
      const rect = element.getBoundingClientRect();
      if (rect.width && (rect.right > width + 1 || rect.left < -1)) return [{ tag: element.tagName, className: element.className, left: Math.round(rect.left), right: Math.round(rect.right), viewport: width }];
      return [];
    }).slice(0, 12);
    return { overflow: document.documentElement.scrollWidth > width, offenders };
  });
  expect(layout).toEqual({ overflow: false, offenders: [] });
});
