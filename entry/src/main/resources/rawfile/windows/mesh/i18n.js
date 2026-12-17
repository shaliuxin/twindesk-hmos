// TwinDesk — Copyright (C) 2026 inukaasith. GPL-3.0, see LICENSE.
// The main process resolves the system/saved preference before loading this window.
'use strict';
// ArkWeb 适配：rawfile URL 没有 query；依次回退——localStorage 保存的语言（macshare-stub 写入）
// → 系统语言自动选择（与桌面版主进程 resolveLanguage 同规则）。用户没选过语言时跟随系统。
const I18n = TwinDeskI18n.create(
  new URLSearchParams(window.location.search).get('language') ||
  (function () { try { return localStorage.getItem('td.language'); } catch (_) { return null; } })() ||
  TwinDeskI18n.resolveLanguage('', navigator.language)
);
window.I18n = I18n;
document.documentElement.lang = I18n.locale;
document.documentElement.dir = I18n.dir;
for (const element of document.querySelectorAll('[data-i18n]')) {
  element.textContent = I18n.t(element.dataset.i18n || element.textContent);
}
for (const element of document.querySelectorAll('[data-i18n-label]')) {
  element.setAttribute('aria-label', I18n.t(element.dataset.i18nLabel));
}
for (const element of document.querySelectorAll('[data-i18n-title]')) {
  element.title = I18n.t(element.dataset.i18nTitle);
}
