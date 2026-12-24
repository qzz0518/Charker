// 高级 (SettingsViews.swift AdvancedView). The Dock switch has no Windows
// counterpart and is left out; 在访达中显示 shows the log in File Explorer.

import { html, useEffect, useState } from '../lib.js';
import { t } from '../core/l10n.js';
import { call, setActionMessage, setPrefs } from '../core/store.js';
import { ActionButton, cx } from '../ui/components.js';
import { Segmented, SettingsGroup, SettingsPage, SliderRow, SwitchRow } from './settings.js';

const report = (err) => setActionMessage(String(err?.message || err));

export default function AdvancedPage({ state }) {
  const p = state.prefs;
  // AppModel.refreshLoginItemStatus: Task Manager can turn the entry off.
  useEffect(() => {
    call('RefreshLaunchAtLogin').catch(() => {});
  }, []);

  return html`<${SettingsPage} title=${t('高级')}>
    <${SettingsGroup} title=${t('外观与语言')}>
      <div class="settings-row">
        <span class="t-body c-primary">${t('语言')}</span>
        <${Segmented}
          label=${t('语言')}
          value=${p.locale}
          style=${{ width: '270px' }}
          segments=${[
            { title: t('跟随系统'), value: '' },
            { title: '简体中文', value: 'zh' },
            { title: 'English', value: 'en' },
          ]}
          onChange=${(locale) => setPrefs({ locale }).catch(() => {})}
        />
      </div>
      <div class="settings-row">
        <span class="t-body c-primary">${t('窗口外观')}</span>
        <${Segmented}
          label=${t('窗口外观')}
          value=${p.appearance}
          style=${{ width: '270px' }}
          segments=${[
            { title: t('跟随系统'), value: 'system' },
            { title: t('浅色'), value: 'light' },
            { title: t('深色'), value: 'dark' },
          ]}
          onChange=${(appearance) => setPrefs({ appearance }).catch(() => {})}
        />
      </div>
    </${SettingsGroup}>

    <${SettingsGroup} title=${t('常规')}>
      <${SwitchRow}
        title=${t('登录时启动')}
        on=${p.launchAtLogin}
        onChange=${(launchAtLogin) => setPrefs({ launchAtLogin }).catch(() => {})}
      />
      <${SliderRow}
        title=${t('轮询间隔')}
        value=${p.pollSeconds}
        min=${3}
        max=${20}
        unit="秒"
        onChange=${(pollSeconds) => setPrefs({ pollSeconds }).catch(() => {})}
      />
    </${SettingsGroup}>

    <${ChargeDoneGroup} state=${state} />

    <${SettingsGroup} title=${t('测试')}>
      <${SwitchRow}
        title=${t('演示模式（模拟充电器）')}
        on=${p.demoMode}
        onChange=${(demoMode) => setPrefs({ demoMode }).catch(() => {})}
      />
    </${SettingsGroup}>

    <${SettingsGroup} title=${t('端口控制')}>
      <${SwitchRow}
        title=${t('允许端口开关')}
        on=${p.demoMode || p.writesEnabled}
        disabled=${p.demoMode}
        onChange=${(writesEnabled) => setPrefs({ writesEnabled }).catch(() => {})}
      />
    </${SettingsGroup}>

    <${SettingsGroup} title=${t('诊断')}>
      <${SwitchRow}
        title=${t('记录原始报文')}
        on=${p.captureRawPayloads}
        onChange=${(captureRawPayloads) => setPrefs({ captureRawPayloads }).catch(() => {})}
      />
      <div class="settings-actions">
        <${ActionButton}
          emphasis="primary"
          title=${t('导出诊断…')}
          onClick=${() => call('ExportDiagnostics').catch(report)}
        />
        <${ActionButton}
          title=${t('在资源管理器中显示')}
          onClick=${() => call('RevealDiagnosticsLog').catch(report)}
        />
      </div>
    </${SettingsGroup}>
  </${SettingsPage}>`;
}

// 充满提醒 (SettingsViews.swift ChargeDoneSettings, #6): one rule — power under
// N W for M minutes after charging — a notification, and optionally the same
// alert POSTed to the user's URL.
function ChargeDoneGroup({ state }) {
  const p = state.prefs;
  const saved = p.chargeDoneWebhookURL || '';
  const [draft, setDraft] = useState(saved);
  useEffect(() => setDraft(saved), [saved]);
  const trimmed = draft.trim();
  const invalid = trimmed !== '' && !/^https?:\/\/[^\s/?#]+/i.test(trimmed);
  const commit = () =>
    trimmed === saved ? Promise.resolve() : setPrefs({ chargeDoneWebhookURL: trimmed });
  const error = state.chargeDone?.webhookError;

  return html`<${SettingsGroup} title=${t('充满提醒')}>
    <${SwitchRow}
      title=${t('充满时通知')}
      on=${p.chargeDoneAlertEnabled}
      onChange=${(chargeDoneAlertEnabled) => setPrefs({ chargeDoneAlertEnabled }).catch(() => {})}
    />
    ${p.chargeDoneAlertEnabled
      ? html`<${SliderRow}
            title=${t('功率低于')}
            value=${p.chargeDoneWatts}
            min=${1}
            max=${10}
            unit="W"
            onChange=${(chargeDoneWatts) => setPrefs({ chargeDoneWatts }).catch(() => {})}
          />
          <${SliderRow}
            title=${t('持续')}
            value=${p.chargeDoneMinutes}
            min=${1}
            max=${10}
            unit="分钟"
            onChange=${(chargeDoneMinutes) => setPrefs({ chargeDoneMinutes }).catch(() => {})}
          />
          <div class="settings-actions">
            <input
              class="field"
              style=${{ flex: 1, minWidth: 0 }}
              type="url"
              spellcheck=${false}
              placeholder=${t('推送网址（可选）')}
              aria-label=${t('推送网址（可选）')}
              value=${draft}
              onInput=${(e) => setDraft(e.currentTarget.value)}
              onChange=${() => commit().catch(report)}
              onKeyDown=${(e) => e.key === 'Enter' && commit().catch(report)}
            />
            <${ActionButton}
              title=${t('发送测试')}
              onClick=${() =>
                commit()
                  .then(() => call('SendTestChargeDoneAlert'))
                  .catch(report)}
            />
          </div>
          <span class=${cx('t-caption para', invalid || error ? 'c-danger' : 'c-tertiary')}>
            ${invalid
              ? t('只支持 http 或 https 网址')
              : error || t('提醒会以 JSON POST 到这个网址，方糖的地址可以直接填。')}
          </span>`
      : null}
  </${SettingsGroup}>`;
}
