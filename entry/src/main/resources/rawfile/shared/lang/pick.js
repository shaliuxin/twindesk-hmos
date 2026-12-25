// TwinDesk — Copyright (C) 2026 inukaasith. GPL-3.0, see LICENSE.
// A window reads English (the fallback) and the language it was opened in (?language=), not every
// catalog: each is about 200 KB to parse. Written in while the page parses, so it runs before the
// page's own scripts. Changing the language restarts TwinDesk, so a window never needs another.
(function () {
  'use strict';
  var language = new URLSearchParams(location.search).get('language');
  // ArkWeb 适配：rawfile URL 没有 query，改从 localStorage 读已保存的语言
  // （由 macshare-stub.js 的 setLanguage 写入，模仿桌面版"保存设置后重启"的机制）。
  if (!language) { try { language = localStorage.getItem('td.language'); } catch (_) {} }
  // ArkWeb 适配：没有保存过语言时，跟随系统语言自动选择（规则与 shared/i18n.js 的
  // resolveLanguage 一致；此处先于 shared/i18n.js 加载，故内联同一套判断）。
  if (!language) {
    try {
      var sys = String(navigator.language || '').replace(/_/g, '-').toLowerCase();
      if (/^zh-(?:hant|tw|hk|mo)(?:-|$)/.test(sys)) language = 'zh-TW';
      else if (/^(zh|zh-cn|zh-sg|zh-hans(?:-[a-z]+)?)$/.test(sys)) language = 'zh-CN';
      else if (/^ru(-|$)/.test(sys)) language = 'ru';
      else if (/^tr(-|$)/.test(sys)) language = 'tr';
      else if (/^de(-|$)/.test(sys)) language = 'de';
      else if (/^es(-|$)/.test(sys)) language = 'es';
      else if (/^(?:he|iw)(-|$)/.test(sys)) language = 'he';
      else if (/^pl(-|$)/.test(sys)) language = 'pl';
      // 旁遮普语目录是果鲁穆奇文字：仅 pa-Guru 或巴基斯坦以外无文字区的 pa 自动选中（与 resolveLanguage 同规则）
      else if (/^pa(?:-guru(?:-|$)|-(?![a-z]{4}(?:-|$))(?!pk(?:-|$))[a-z0-9]+(?:-|$)|$)/.test(sys)) language = 'pa';
      else if (/^it(-|$)/.test(sys)) language = 'it';
      else if (/^uk(-|$)/.test(sys)) language = 'uk';
      else if (/^si(-|$)/.test(sys)) language = 'si';
      else if (/^pt(-|$)/.test(sys)) language = 'pt-BR';
    } catch (_) {}
  }
  if (['zh-CN', 'zh-TW', 'ru', 'tr', 'pt-BR', 'de', 'es', 'he', 'pl', 'pa', 'it', 'uk', 'si'].indexOf(language) < 0) return;
  var src = document.currentScript.src.replace(/pick\.js([?#].*)?$/, language + '.js');
  document.write('<script src="' + src + '"></' + 'script>');
})();
