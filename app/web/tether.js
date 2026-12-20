/* 相机会话只存在于当前窗口，不进入工程快照。 */
'use strict';
window.TetherUI = ({call, html, setHTML, clean, merge, available, prepareConnect}) => {
  let panel, state, timer, poll, command, stopping, discovering = false, touched = false;
  let error = '', notices = [], painted = '', shot = null;
  const active = () => discovering || !!state?.deviceId && ['connecting','ready','transferring'].includes(state.status);

  function render() {
    if (!panel || !panel.querySelector('#tetherState')) return;
    const devices = Array.isArray(state?.devices) ? state.devices : [];
    const current = devices.find(d => d.id === state?.deviceId);
    const locked = !!command || !!stopping || !available();
    const message = state?.message || (command ? '正在查找本机相机…' : '未连接相机');
    const content = html`
      ${state?.simulated === true ? html`<p class="notice warn"><strong>模拟联机</strong> · 隔离测试设备</p>` : ''}
      <p role="status">${clean(message)}</p>
      ${error ? html`<p class="notice warn" role="alert">${error}</p>` : ''}
      ${!devices.length && !command && !error ? html`<p class="muted">未发现相机。连接本机相机后可重新查找。</p>` : ''}
      ${current ? html`<p><strong>${clean(current.name)}</strong> · 已收 ${state.received ?? 0} 张 · 待处理 ${state.pending ?? 0} 项</p>` : ''}
      ${current?.canReceive && !current.canTrigger && state.status === 'ready' ? html`<p>请在相机上按快门</p>` : ''}
      ${devices.map((d, i) => html`<div class="work-device"><span>${clean(d.name)}<small>${[d.canReceive && '可接收',d.canTrigger && '可触发'].filter(Boolean).join(' · ') || '设备未报告可用能力'}</small></span>
        <button type="button" class="small" data-tether="connect" data-device="${i}" ${locked || active() && state?.deviceId ? 'disabled' : ''}>${d.recoverable === true ? '重新连接并恢复' : '连接…'}</button></div>`)}
      <div class="work-actions">
        ${current?.canTrigger === true ? html`<button type="button" class="main" data-tether="trigger" ${locked || state.status !== 'ready' || error || shot ? 'disabled' : ''}>触发快门</button>` : ''}
        <button type="button" data-tether="discover" ${locked || active() && state?.deviceId ? 'disabled' : ''}>重新查找</button>
        ${state?.deviceId || discovering ? html`<button type="button" data-tether="disconnect" ${locked ? 'disabled' : ''}>断开</button>` : ''}
      </div>
      ${notices.length ? html`<ul class="errors">${notices.map(n => html`<li>${n}</li>`)}</ul>` : ''}
    `;
    const box = panel.querySelector('#tetherState');
    if (painted === content.s && box.childNodes.length) return;
    painted = content.s;
    const focus = box.contains(document.activeElement) ? document.activeElement.dataset : null;
    setHTML(box, content);
    if (focus) Array.from(box.querySelectorAll('button')).find(b =>
      b.dataset.tether === focus.tether && b.dataset.device === focus.device && !b.disabled)?.focus({preventScroll:true});
  }

  function accept(res) {
    if (!res || res.cancelled) return;
    state = res;
    error = '';
    if (shot) {
      if (state.deviceId !== shot.deviceId || ['idle','disconnected','error'].includes(state.status)) shot = null;
      else {
        if (state.status === 'transferring') shot.transferred = true;
        if (state.status === 'ready' && performance.now() - shot.started >= 1000 &&
          (shot.transferred || res.received > shot.received || performance.now() - shot.started >= 16000)) shot = null;
      }
    }
    const {added, dup, errs} = merge(res);
    notices = [...errs, ...(added.length ? [`已接收 ${added.length} 张照片`] : []),
      ...(dup ? [`已跳过 ${dup} 张重复照片`] : []), ...notices].slice(0, 12);
    render();
  }

  function schedule() {
    clearTimeout(timer);
    if (!active() || command || poll || stopping || !available()) return;
    timer = setTimeout(() => {
      poll = Promise.resolve().then(() => call('tetherPoll', {})).then(accept, showError).finally(() => {
        poll = null;
        schedule();
      });
    }, 500);
  }

  function showError(e) {
    error = clean(e?.message || e, 300) || '相机操作失败，请重试。';
    render();
  }

  function perform(op, data = {}) {
    if (command || stopping || !available()) return;
    clearTimeout(timer);
    touched = true;
    command = Promise.resolve(poll).then(async () => {
      if (stopping) return;
      // A pending poll may update the device or ready status before the click is sent.
      if (op === 'tetherTrigger' && (state?.deviceId !== data.deviceId || state.status !== 'ready'
        || error || shot || !state.devices?.some(d => d.id === data.deviceId && d.canTrigger === true))) return;
      if (op === 'tetherConnect') {
        await prepareConnect();
        if (stopping) return;
      }
      if (op === 'tetherTrigger') shot = {deviceId:data.deviceId,started:performance.now(),received:state.received ?? 0,transferred:false};
      const res = await call(op, data);
      if (op === 'tetherDiscover' && !res?.cancelled) discovering = !!panel;
      accept(res);
    }).catch(showError).finally(() => {
      command = null;
      render();
      schedule();
    });
    render();
  }

  function disconnect() {
    if (stopping) return stopping;
    if (!touched) return Promise.resolve();
    discovering = false;
    clearTimeout(timer);
    stopping = Promise.all([poll, command]).then(async () => {
      accept(await call('tetherDisconnect', {}));
      touched = false;
    }).finally(() => {
      stopping = null;
      render();
    });
    render();
    return stopping;
  }

  return {
    mount(el) {
      if (panel === el && el.querySelector('#tetherState')) { render(); return; }
      const opening = !panel;
      panel = el;
      setHTML(el, html`<h2>相机联机</h2><p class="lead">从本机相机接收新片。连接时选择收片目录。</p><div id="tetherState" class="work-status"></div>`);
      el.querySelector('#tetherState').addEventListener('click', e => {
        const b = e.target.closest('button[data-tether]');
        if (!b || b.disabled || command || stopping || !available()) return;
        const action = b.dataset.tether;
        const device = state?.devices?.[Number(b.dataset.device)];
        if (action === 'discover') perform('tetherDiscover');
        if (action === 'connect' && device) perform('tetherConnect', {deviceId:device.id,resume:device.recoverable === true});
        if (action === 'trigger' && e.isTrusted && e.detail <= 1) perform('tetherTrigger', {deviceId:state.deviceId,requestId:crypto.randomUUID()});
        if (action === 'disconnect') disconnect().catch(showError);
      });
      render();
      if (opening && !state?.deviceId) perform('tetherDiscover');
    },
    leave() {
      if (!panel) return;
      panel = null; discovering = false;
      if (!active()) clearTimeout(timer);
    },
    disconnect,
    reset() { state = null; shot = null; error = ''; notices = []; panel = null; painted = ''; },
  };
};
