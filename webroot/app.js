(function () {
  'use strict';

  var CTL = '/data/adb/modules/battery_charge_helper/bin/ctl.sh';
  var cbSeq = 0;
  var activeDrags = 0;
  var inflight = 0;
  var dragging = {};
  var sliders = {};
  var state = {
    profile: 'balanced',
    pss_mode: 'dynamic'
  };
  var consoleMode = '';
  var logPinBottom = true;
  var logAutoScrolling = false;

  function $(id) { return document.getElementById(id); }

  function toast(msg) {
    var el = $('toast');
    el.textContent = msg;
    el.classList.add('show');
    clearTimeout(toast._t);
    toast._t = setTimeout(function () { el.classList.remove('show'); }, 1500);
  }

  function hasBridge() {
    return !!(window.ksu && typeof window.ksu.exec === 'function');
  }

  function execCmd(cmd) {
    return new Promise(function (resolve) {
      if (!hasBridge()) {
        resolve({ errno: -1, stdout: '', stderr: 'no bridge' });
        return;
      }
      var cbName = '_bch_cb_' + (++cbSeq) + '_' + Date.now();
      var done = false;
      var timer = setTimeout(function () {
        if (done) return;
        done = true;
        delete window[cbName];
        resolve({ errno: -3, stdout: '', stderr: 'timeout' });
      }, 10000);

      window[cbName] = function (errno, stdout, stderr) {
        if (done) return;
        done = true;
        clearTimeout(timer);
        delete window[cbName];
        resolve({ errno: Number(errno), stdout: String(stdout || ''), stderr: String(stderr || '') });
      };

      try {
        window.ksu.exec(cmd, '{}', cbName);
      } catch (e) {
        if (!done) {
          done = true;
          clearTimeout(timer);
          delete window[cbName];
          resolve({ errno: -2, stdout: '', stderr: String(e) });
        }
      }
    });
  }

  function ctl(args, isWrite) {
    if (isWrite) inflight++;
    return execCmd('sh ' + CTL + ' ' + args).then(function (r) {
      if (isWrite) inflight = Math.max(0, inflight - 1);
      return r;
    });
  }

  function parseKV(text) {
    var out = {};
    String(text || '').split(/\r?\n/).forEach(function (line) {
      var i = line.indexOf('=');
      if (i > 0) out[line.slice(0, i)] = line.slice(i + 1);
    });
    return out;
  }

  // GPU 合成自定义触控滑块（零重排、零 gradient 重绘）
  function createSlider(id, group, onInput, onCommit) {
    var el = $(id);
    var track = el.querySelector('.mcg-track');
    var fill = el.querySelector('.mcg-fill');
    var thumb = el.querySelector('.mcg-thumb');
    var min = Number(el.getAttribute('data-min'));
    var max = Number(el.getAttribute('data-max'));
    var value = Number(el.getAttribute('data-value'));
    var rect = null;
    var pointerId = null;
    var startX = 0;
    var startY = 0;
    var startVal = value;
    var intent = 'pending';
    var rafId = 0;
    var pendingRatio = null;

    function paint(val) {
      var ratio = max > min ? (val - min) / (max - min) : 0;
      if (ratio < 0) ratio = 0;
      if (ratio > 1) ratio = 1;
      var w = rect ? rect.width : track.clientWidth;
      fill.style.transform = 'scaleX(' + ratio.toFixed(4) + ')';
      thumb.style.transform = 'translate3d(' + (ratio * w).toFixed(1) + 'px, -50%, 0)';
    }

    function setValue(val, silent) {
      var v = Math.round(Number(val));
      if (isNaN(v)) return;
      if (v < min) v = min;
      if (v > max) v = max;
      var changed = v !== value;
      value = v;
      el.setAttribute('data-value', String(v));
      el.setAttribute('aria-valuenow', String(v));
      paint(v);
      if (!silent && changed && onInput) onInput(v);
    }

    function ratioFromClientX(clientX) {
      if (!rect || rect.width <= 0) rect = track.getBoundingClientRect();
      var r = (clientX - rect.left) / rect.width;
      if (r < 0) r = 0;
      if (r > 1) r = 1;
      return r;
    }

    function flushFrame() {
      rafId = 0;
      if (pendingRatio === null) return;
      var r = pendingRatio;
      pendingRatio = null;
      var w = rect ? rect.width : track.clientWidth;
      fill.style.transform = 'scaleX(' + r.toFixed(4) + ')';
      thumb.style.transform = 'translate3d(' + (r * w).toFixed(1) + 'px, -50%, 0)';
      var snapped = Math.round(min + r * (max - min));
      if (snapped !== value) {
        value = snapped;
        el.setAttribute('data-value', String(snapped));
        el.setAttribute('aria-valuenow', String(snapped));
        if (onInput) onInput(snapped);
      }
    }

    el.addEventListener('pointerdown', function (e) {
      if (pointerId !== null) return;
      pointerId = e.pointerId;
      startX = e.clientX;
      startY = e.clientY;
      startVal = value;
      intent = 'pending';
      rect = track.getBoundingClientRect();
    });

    el.addEventListener('pointermove', function (e) {
      if (e.pointerId !== pointerId || intent === 'scroll') return;
      var dx = Math.abs(e.clientX - startX);
      var dy = Math.abs(e.clientY - startY);
      if (intent === 'pending') {
        if (dy >= 8 && dy > dx) {
          intent = 'scroll';
          pointerId = null;
          rect = null;
          return;
        }
        if (dx >= 6 && dx >= dy) {
          intent = 'drag';
          dragging[group] = true;
          activeDrags++;
          el.classList.add('is-dragging');
          if (el.setPointerCapture) {
            try { el.setPointerCapture(pointerId); } catch (_) {}
          }
        } else {
          return;
        }
      }
      e.preventDefault();
      pendingRatio = ratioFromClientX(e.clientX);
      if (!rafId) rafId = requestAnimationFrame(flushFrame);
    });

    function finishDrag(e) {
      if (e.pointerId !== pointerId) return;
      if (intent === 'drag') {
        if (rafId) {
          cancelAnimationFrame(rafId);
          rafId = 0;
          flushFrame();
        }
        if (el.releasePointerCapture) {
          try { el.releasePointerCapture(pointerId); } catch (_) {}
        }
        el.classList.remove('is-dragging');
        dragging[group] = false;
        activeDrags = Math.max(0, activeDrags - 1);
        paint(value);
        if (onCommit) onCommit(value);
      }
      pointerId = null;
      rect = null;
      intent = 'pending';
    }

    function cancelDrag(e) {
      if (e.pointerId !== pointerId) return;
      if (intent === 'drag') {
        if (rafId) {
          cancelAnimationFrame(rafId);
          rafId = 0;
        }
        pendingRatio = null;
        if (el.releasePointerCapture) {
          try { el.releasePointerCapture(pointerId); } catch (_) {}
        }
        el.classList.remove('is-dragging');
        dragging[group] = false;
        activeDrags = Math.max(0, activeDrags - 1);
        setValue(startVal, false);
      }
      pointerId = null;
      rect = null;
      intent = 'pending';
    }

    el.addEventListener('pointerup', finishDrag);
    el.addEventListener('pointercancel', cancelDrag);

    return {
      get: function () { return value; },
      set: function (v, silent) { setValue(v, silent !== false); },
      refreshLayout: function () { rect = null; paint(value); }
    };
  }

  function setBoxEnabled(id, on) {
    var el = $(id);
    if (!el) return;
    if (on) el.classList.remove('disabled-box');
    else el.classList.add('disabled-box');
  }

  function renderProfile(p) {
    if (p === 'gentle') p = 'balanced';
    state.profile = p;
    document.querySelectorAll('#profileGrid .prof-btn').forEach(function (btn) {
      btn.classList.toggle('active', btn.getAttribute('data-profile') === p);
    });
    var isManual = p === 'manual';
    var isAgg = p === 'aggressive';
    var isAutoSmooth = (p === 'balanced' || p === 'fast');
    var smoothPanel = $('smoothPanel');
    if (smoothPanel) smoothPanel.classList.toggle('hidden', !isAutoSmooth);
    $('aggressivePanel').classList.toggle('hidden', !isAgg);
    var panel = $('manualPanel');
    panel.classList.toggle('hidden', !isManual);
    if (isManual) {
      requestAnimationFrame(function () {
        if (sliders.manualPower) sliders.manualPower.refreshLayout();
        if (sliders.tempStop) sliders.tempStop.refreshLayout();
        if (sliders.tempResume) sliders.tempResume.refreshLayout();
      });
    }
  }

  function renderPssMode(m) {
    state.pss_mode = m;
    document.querySelectorAll('#pssSeg .seg-btn').forEach(function (btn) {
      btn.classList.toggle('active', btn.getAttribute('data-pss') === m);
    });
    var enabled = m === 'dynamic' && $('unlockEn').checked;
    setBoxEnabled('pssSocBox', enabled);
    if (!enabled) {
      $('pssSocSliderWrap').classList.add('hidden');
      $('pssSocEditBtn').textContent = '调整';
    }
  }

  function renderStatus(d) {
    if (!d || !d.dev_code) return;
    $('devCode').textContent = (d.dev_name && d.dev_name !== d.dev_code) ? (d.dev_name + ' ' + d.dev_code) : d.dev_code;

    var isPlugged = (d.usb_online === '1' || d.wls_online === '1');
    var isSusp = (d.user_suspended === '1' || d.module_suspended === '1' || d.temp_stopped === '1' || d.soc_stopped === '1');
    var isPaused = isSusp || (isPlugged && (d.bat_status === 'Not charging' || d.bat_status === 'Full'));
    var isCharging = !isPaused && d.bat_status === 'Charging';
    var isDischarging = !isCharging && !isPaused;

    var pauseParts = [];
    if (d.temp_stopped === '1') pauseParts.push('温度达停充线');
    if (d.soc_stopped === '1') pauseParts.push('电量达上限');
    var pauseReason = pauseParts.length
      ? pauseParts.join('、')
      : ((d.user_suspended === '1' || d.module_suspended === '1')
          ? '策略/手动停充'
          : (d.bat_status === 'Full' ? '已充满' : '系统暂停'));

    var negSign = (d.bat_status === 'Discharging' || isDischarging);
    var pwrNum = Number(d.power_mw || 0) / 1000;
    var pwrStr = pwrNum.toFixed(1);
    $('powerW').textContent = (negSign && pwrStr !== '0.0' ? '-' : '') + pwrStr;
    $('socPct').textContent = d.soc || '--';
    var curNum = Math.abs(Number(d.current_ma || 0));
    $('currentMa').textContent = (negSign && curNum > 0 ? '-' : '') + curNum + ' mA';
    $('voltageV').textContent = (Number(d.voltage_mv || 0) / 1000).toFixed(2) + ' V';
    $('tempC').textContent = (Number(d.temp_deci || 0) / 10).toFixed(1) + ' °C';
    var capWEl = $('capW');
    if (isCharging) {
      if (d.cap_unlimited === '1') {
        capWEl.textContent = '上限 全速';
      } else if (d.cap_max_w) {
        capWEl.textContent = '上限 ' + (d.cap_w || '--') + '/' + d.cap_max_w + 'W';
      } else {
        capWEl.textContent = '上限 ' + (d.cap_w || '--') + 'W';
      }
      capWEl.classList.remove('hidden');
    } else {
      capWEl.textContent = '';
      capWEl.classList.add('hidden');
    }

    var batStEl = $('batStatus');
    if (isPaused) {
      batStEl.textContent = '充电暂停（' + pauseReason + '）';
      batStEl.className = 'soc-sub paused';
    } else if (isCharging) {
      batStEl.textContent = '充电中';
      batStEl.className = 'soc-sub charging';
    } else {
      batStEl.textContent = '耗电中';
      batStEl.className = 'soc-sub discharging';
    }

    var protoEl = $('protoInfo');
    var showProto = isPlugged && !isDischarging;
    if (!showProto) {
      protoEl.textContent = '';
      protoEl.classList.add('hidden');
    } else {
      protoEl.textContent = '协议：' + (d.real_type || '--') + (Number(d.power_max_w || 0) > 0 ? (' · ' + d.power_max_w + 'W') : '');
      protoEl.classList.remove('hidden');
    }

    var reasonEl = $('capReasonInfo');
    var showReason = isCharging && !!d.cap_reason;
    if (!showReason) {
      reasonEl.textContent = '';
      reasonEl.classList.add('hidden');
    } else {
      reasonEl.textContent = d.cap_reason;
      reasonEl.classList.remove('hidden');
    }
    var metaLine = $('metaLine');
    if (metaLine) {
      metaLine.classList.toggle('hidden', !showProto && !showReason);
    }

    var cmpBox = $('capCompareBox');
    var fccMah = Number(d.cap_fcc_mah || 0);
    if (cmpBox) {
      if (fccMah > 0) {
        var lockedMah = Number(d.cap_locked_mah || fccMah);
        var unlockedMah = Number(d.cap_unlocked_mah || fccMah);
        var gainMah = Number(d.cap_gain_mah || 0);
        var deltaEl = $('capCmpDelta');
        var isMeasured = d.cap_mode === 'measured';
        var lLbl = $('capLockedLbl');
        var uLbl = $('capUnlockedLbl');
        if (lLbl) lLbl.textContent = isMeasured ? '锁容前' : '当前满充';
        if (uLbl) uLbl.textContent = isMeasured ? '实测解锁后' : '预计解锁';
        $('capLockedVal').textContent = lockedMah + ' mAh';
        $('capUnlockedVal').textContent = unlockedMah + ' mAh';
        if (gainMah > 0 && lockedMah > 0) {
          var pct = (gainMah * 100 / lockedMah).toFixed(1);
          deltaEl.textContent = '+' + gainMah + ' mAh (+' + pct + '%)';
          deltaEl.className = 'cap-cmp-delta ok';
        } else {
          deltaEl.textContent = '当前未锁容';
          deltaEl.className = 'cap-cmp-delta';
        }
        var subParts = [];
        if (Number(d.cap_qmax_mah || 0) > 0) subParts.push('化学 ' + d.cap_qmax_mah + 'mAh');
        if (Number(d.cap_design_mah || 0) > 0) subParts.push('出厂 ' + d.cap_design_mah + 'mAh');
        if (Number(d.cap_cycle || 0) > 0) subParts.push('循环 ' + d.cap_cycle + '次');
        if (Number(d.cap_soh || 0) > 0) subParts.push('健康度 ' + d.cap_soh + '%');
        if (d.cap_basis) subParts.push(d.cap_basis);
        $('capCmpSub').textContent = subParts.join(' · ');
        cmpBox.classList.remove('hidden');
      } else {
        cmpBox.classList.add('hidden');
      }
    }

    $('suspendAlert').classList.toggle('hidden', !isSusp);
    $('daemonAlert').classList.toggle('hidden', d.daemon_running === '1');
    if (isSusp) {
      $('suspendTitle').textContent = '充电暂停：' + pauseReason;
    }

    var baaEl = $('baaText');
    var baaHint = $('baaHint');
    var bSt = d.baa_state || 'not_mounted';
    if (bSt === 'active') {
      baaEl.textContent = '已生效';
      baaEl.className = 'state-chip ok';
      baaHint.classList.add('hidden');
      baaHint.textContent = '';
    } else if (bSt === 'disabled') {
      baaEl.textContent = '已关闭';
      baaEl.className = 'state-chip';
      baaHint.classList.add('hidden');
      baaHint.textContent = '';
    } else if (bSt === 'no_target') {
      baaEl.textContent = '无机型配置';
      baaEl.className = 'state-chip warn';
      baaHint.className = 'baa-hint warn';
      baaHint.textContent = d.baa_hint || '没有目标机型配置文件';
    } else if (bSt === 'fail') {
      baaEl.textContent = '挂载受限';
      baaEl.className = 'state-chip danger';
      baaHint.className = 'baa-hint danger';
      baaHint.textContent = d.baa_hint || '挂载失败，请开关重试或查看日志';
    } else {
      baaEl.textContent = '未挂载';
      baaEl.className = 'state-chip warn';
      baaHint.className = 'baa-hint info';
      baaHint.textContent = d.baa_hint || '尚未挂载，请将「电池解容」开关关一下再重新打开';
    }
    $('pssStateText').textContent = d.pss_state === 'disabled' ? '保护生效中' : '待命中';

    renderProfile(d.profile || 'balanced');

    if (!dragging.manualPower) {
      var mw = Number(d.manual_power_w || 45);
      sliders.manualPower.set(mw, true);
      $('manualPowerVal').textContent = mw + ' W';
    }

    if (!dragging.temp) {
      var tsEn = d.temp_stop_enable === '1';
      $('tempStopEn').checked = tsEn;
      var ts = Number(d.temp_stop_c || 46);
      var tr = Number(d.temp_resume_c || 41);
      sliders.tempStop.set(ts, true);
      sliders.tempResume.set(tr, true);
      $('tempStopVal').textContent = ts + ' °C';
      $('tempResumeVal').textContent = tr + ' °C';
      setBoxEnabled('tempStopBox', tsEn);
    }

    if (!dragging.soc) {
      var ssEn = d.soc_stop_enable === '1';
      $('socStopEn').checked = ssEn;
      var ss = Number(d.soc_stop_pct || 85);
      var sr = Number(d.soc_resume_pct || 80);
      sliders.socStop.set(ss, true);
      sliders.socResume.set(sr, true);
      $('socStopVal').textContent = ss + ' %';
      $('socResumeVal').textContent = sr + ' %';
      setBoxEnabled('socStopBox', ssEn);
    }

    $('freeppsEn').checked = d.freepps_enable === '1';
    var smOn = d.smooth_enable !== '0';
    var smEn = $('smoothEn');
    if (smEn) smEn.checked = smOn;
    var smChip = $('smoothChip');
    if (smChip) {
      smChip.textContent = smOn ? '已开启' : '已关闭';
      smChip.className = 'state-chip' + (smOn ? ' ok' : '');
    }
    var smHint = $('smoothHint');
    if (smHint) {
      smHint.textContent = smOn
        ? '按温度提前预判缓降，避免撞温度墙忽高忽低'
        : '已固定当前档位峰值上限，不做温度预判降功（保留 53°C 极端兜底）';
    }
    var stOn = d.screen_therm_relax_enable !== '0';
    $('screenThermEn').checked = stOn;
    var stChip = $('screenThermChip');
    if (stOn && d.therm_relaxed === '1') {
      stChip.textContent = '生效中';
      stChip.className = 'state-chip ok';
    } else if (stOn) {
      stChip.textContent = '已开启';
      stChip.className = 'state-chip ok';
    } else {
      stChip.textContent = '已关闭';
      stChip.className = 'state-chip';
    }
    $('thermRelaxEn').checked = d.therm_relax_enable === '1';
    var trChip = $('thermRelaxChip');
    if (d.therm_relaxed === '1') {
      trChip.textContent = '已关闭温控';
      trChip.className = 'state-chip danger';
    } else if (d.therm_relax_enable === '1') {
      trChip.textContent = '已开启';
      trChip.className = 'state-chip danger';
    } else {
      trChip.textContent = '高危';
      trChip.className = 'state-chip danger';
    }
    var ppsChip = $('ppsChip');
    if (d.freepps_enable !== '1') {
      ppsChip.textContent = '已关闭';
      ppsChip.className = 'state-chip';
    } else if (isPlugged && d.pd_verified === '1') {
      ppsChip.textContent = '已解锁';
      ppsChip.className = 'state-chip ok';
    } else if (!isPlugged) {
      ppsChip.textContent = '已就绪';
      ppsChip.className = 'state-chip ok';
    } else {
      ppsChip.textContent = '待握手';
      ppsChip.className = 'state-chip';
    }
    $('unlockEn').checked = d.unlock_enable === '1';
    $('cloudEn').checked = d.cloud_guard_enable === '1';

    if (!dragging.pss) {
      var low = Number(d.pss_low_soc || 25);
      sliders.pssSoc.set(low, true);
      $('pssSocVal').textContent = low + ' %';
    }
    renderPssMode(d.pss_mode || 'dynamic');

    var csvCnt = Number(d.csv_count || 0);
    if (!isFinite(csvCnt) || csvCnt < 0) csvCnt = 0;
    var socDelta = Number(d.csv_soc_delta || 0);
    if (!isFinite(socDelta) || socDelta < 0) socDelta = 0;
    $('csvCountChip').textContent = csvCnt > 0 ? (csvCnt + ' 点 · Δ' + socDelta + '%') : '0 点';
    $('csvCountChip').className = 'state-chip' + (d.csv_log_enable === '1' ? ' ok' : '');
    $('csvLogEn').checked = d.csv_log_enable === '1';
  }

  function shortTime(ts) {
    var m = String(ts || '').match(/(\d{2}:\d{2})(?::\d{2})?/);
    return m ? m[1] : '--';
  }

  function parseTimeSec(ts) {
    var m = String(ts || '').match(/(\d{2}):(\d{2}):(\d{2})/);
    if (!m) return null;
    return Number(m[1]) * 3600 + Number(m[2]) * 60 + Number(m[3]);
  }

  function formatDuration(rows) {
    if (rows.length < 2) return '--';
    var t0 = parseTimeSec(rows[0].time);
    var t1 = parseTimeSec(rows[rows.length - 1].time);
    if (t0 === null || t1 === null) return rows.length + ' 条';
    var diff = t1 - t0;
    if (diff < 0) diff += 86400;
    if (diff < 60) return diff + '秒';
    var h = Math.floor(diff / 3600);
    var m = Math.floor((diff % 3600) / 60);
    var s = diff % 60;
    if (h > 0) return h + '时' + m + '分';
    return m + '分' + s + '秒';
  }

  function escapeXml(str) {
    return String(str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  function buildLineSvg(opts) {
    var W = 360;
    var H = 148;
    var padL = 36;
    var padR = 10;
    var padT = 10;
    var padB = 22;
    var pw = W - padL - padR;
    var ph = H - padT - padB;
    var vals = opts.values;
    var refs = opts.refValues || null;
    var n = vals.length;

    var minV = Infinity;
    var maxV = -Infinity;
    for (var i = 0; i < n; i++) {
      if (vals[i] < minV) minV = vals[i];
      if (vals[i] > maxV) maxV = vals[i];
      if (refs && isFinite(refs[i]) && refs[i] > 0) {
        if (refs[i] < minV) minV = refs[i];
        if (refs[i] > maxV) maxV = refs[i];
      }
    }
    if (!isFinite(minV) || !isFinite(maxV)) { minV = 0; maxV = 10; }

    var minSpan = opts.minSpan || 2;
    if (opts.zeroBase && minV > 0) minV = 0;
    if (maxV - minV < minSpan) {
      var mid = (maxV + minV) / 2;
      minV = opts.zeroBase ? Math.max(0, mid - minSpan / 2) : (mid - minSpan / 2);
      maxV = minV + minSpan;
    } else {
      var margin = (maxV - minV) * 0.08;
      minV = opts.zeroBase ? Math.max(0, minV - margin * 0.25) : (minV - margin);
      maxV = maxV + margin;
    }
    if (maxV <= minV) maxV = minV + 1;

    function xOf(idx) {
      return padL + (n > 1 ? (idx / (n - 1)) * pw : pw / 2);
    }
    function yOf(v) {
      return padT + ph - ((v - minV) / (maxV - minV)) * ph;
    }

    var pts = [];
    for (var j = 0; j < n; j++) {
      pts.push(xOf(j).toFixed(1) + ',' + yOf(vals[j]).toFixed(1));
    }
    var baseY = (padT + ph).toFixed(1);
    var areaD = 'M' + xOf(0).toFixed(1) + ',' + baseY +
      ' L' + pts.join(' L') +
      ' L' + xOf(n - 1).toFixed(1) + ',' + baseY + ' Z';
    var lineD = 'M' + pts.join(' L');

    var refSvg = '';
    if (refs) {
      var refPts = [];
      for (var r = 0; r < n; r++) {
        if (isFinite(refs[r]) && refs[r] > 0) {
          refPts.push(xOf(r).toFixed(1) + ',' + yOf(refs[r]).toFixed(1));
        }
      }
      if (refPts.length >= 2) {
        refSvg = '<path class="chart-ref-line" d="M' + refPts.join(' L') + '"/>';
      }
    }

    var yMid = (minV + maxV) / 2;
    var yTicks = [
      { v: maxV, y: padT },
      { v: yMid, y: padT + ph / 2 },
      { v: minV, y: padT + ph }
    ];
    var gridSvg = yTicks.map(function (t) {
      var label = t.v.toFixed(opts.digits || 0) + (opts.unit || '');
      return '<line class="chart-grid-line" x1="' + padL + '" y1="' + t.y.toFixed(1) +
        '" x2="' + (W - padR) + '" y2="' + t.y.toFixed(1) + '"/>' +
        '<text class="chart-axis-text" x="' + (padL - 5) + '" y="' + (t.y + 3).toFixed(1) +
        '" text-anchor="end">' + escapeXml(label) + '</text>';
    }).join('');

    var tStart = shortTime(opts.times[0]);
    var tMid = shortTime(opts.times[Math.floor((n - 1) / 2)]);
    var tEnd = shortTime(opts.times[n - 1]);
    var xAxisSvg =
      '<text class="chart-axis-text" x="' + padL + '" y="' + (H - 5) + '" text-anchor="start">' + escapeXml(tStart) + '</text>' +
      '<text class="chart-axis-text" x="' + (padL + pw / 2).toFixed(1) + '" y="' + (H - 5) + '" text-anchor="middle">' + escapeXml(tMid) + '</text>' +
      '<text class="chart-axis-text" x="' + (W - padR) + '" y="' + (H - 5) + '" text-anchor="end">' + escapeXml(tEnd) + '</text>';

    return '<svg class="chart-svg" viewBox="0 0 ' + W + ' ' + H + '" preserveAspectRatio="xMidYMid meet">' +
      gridSvg +
      '<path class="' + opts.areaClass + '" d="' + areaD + '"/>' +
      refSvg +
      '<path class="' + opts.lineClass + '" d="' + lineD + '"/>' +
      xAxisSvg +
      '</svg>';
  }

  function renderCharts(raw) {
    var wrap = $('chartsWrap');
    var hint = $('chartHint');
    var socWarn = $('chartSocWarn');
    var pBlock = $('powerChartBlock');
    var tBlock = $('tempChartBlock');
    wrap.classList.remove('hidden');

    var rows = [];
    String(raw || '').split(/\r?\n/).forEach(function (line) {
      if (!line.trim()) return;
      var parts = line.split(',');
      if (parts.length < 4) return;
      var pwr = Number(parts[1]);
      var cap = Number(parts[2]);
      var tmp = Number(parts[3]);
      var soc = parts.length >= 5 ? Number(parts[4]) : NaN;
      if (!isFinite(pwr) || !isFinite(tmp)) return;
      rows.push({
        time: parts[0],
        power: Math.max(0, pwr),
        cap: isFinite(cap) && cap > 0 ? cap : null,
        temp: tmp,
        soc: isFinite(soc) ? soc : null
      });
    });

    if (rows.length < 2) {
      hint.textContent = '数据不足（至少需要 2 个采样点），请开启「采集数据」并插电片刻后再画曲线';
      hint.classList.remove('hidden');
      socWarn.classList.add('hidden');
      pBlock.classList.add('hidden');
      tBlock.classList.add('hidden');
      return;
    }

    hint.classList.add('hidden');
    pBlock.classList.remove('hidden');
    tBlock.classList.remove('hidden');

    var times = rows.map(function (r) { return r.time; });
    var powers = rows.map(function (r) { return r.power; });
    var caps = rows.map(function (r) { return r.cap === null ? NaN : r.cap; });
    var temps = rows.map(function (r) { return r.temp; });

    var pSum = 0;
    var pMax = -Infinity;
    var tMin = Infinity;
    var tMax = -Infinity;
    var socMin = Infinity;
    var socMax = -Infinity;
    var socFirst = null;
    var socLast = null;
    for (var i = 0; i < rows.length; i++) {
      pSum += powers[i];
      if (powers[i] > pMax) pMax = powers[i];
      if (temps[i] < tMin) tMin = temps[i];
      if (temps[i] > tMax) tMax = temps[i];
      if (rows[i].soc !== null) {
        if (socFirst === null) socFirst = rows[i].soc;
        socLast = rows[i].soc;
        if (rows[i].soc < socMin) socMin = rows[i].soc;
        if (rows[i].soc > socMax) socMax = rows[i].soc;
      }
    }
    var pAvg = pSum / rows.length;
    var tDelta = temps[temps.length - 1] - temps[0];

    $('pwrAvg').textContent = pAvg.toFixed(1) + 'W';
    $('pwrMax').textContent = pMax.toFixed(1) + 'W';
    $('pwrDur').textContent = formatDuration(rows);
    if (socFirst !== null && socLast !== null && isFinite(socMin) && isFinite(socMax)) {
      var socSpan = socMax - socMin;
      var socDiff = socLast - socFirst;
      $('pwrSoc').textContent = socFirst + '%→' + socLast + '% (' + (socDiff >= 0 ? '+' : '') + socDiff + '%)';
      if (socSpan < 5) {
        socWarn.textContent = '当前电量变化 ' + socSpan + '%（' + socFirst + '% → ' + socLast + '%），充够 5% 以上曲线更具参考价值（以下为当前实时预览）';
        socWarn.classList.remove('hidden');
      } else {
        socWarn.classList.add('hidden');
      }
    } else {
      $('pwrSoc').textContent = '--';
      socWarn.classList.add('hidden');
    }

    $('tmpMax').textContent = tMax.toFixed(1) + '°C';
    $('tmpMin').textContent = tMin.toFixed(1) + '°C';
    $('tmpDelta').textContent = (tDelta > 0 ? '+' : '') + tDelta.toFixed(1) + '°C';

    $('powerChart').innerHTML = buildLineSvg({
      times: times,
      values: powers,
      refValues: caps,
      zeroBase: true,
      minSpan: 10,
      digits: 0,
      unit: 'W',
      lineClass: 'chart-series-power',
      areaClass: 'chart-area-power'
    });

    $('tempChart').innerHTML = buildLineSvg({
      times: times,
      values: temps,
      zeroBase: false,
      minSpan: 4,
      digits: 1,
      unit: '°',
      lineClass: 'chart-series-temp',
      areaClass: 'chart-area-temp'
    });
  }

  function renderLogText(text, forceBottom) {
    var box = $('consoleBox');
    if (!box) return;
    box.textContent = text;
    if (forceBottom || logPinBottom) {
      logAutoScrolling = true;
      requestAnimationFrame(function () {
        box.scrollTop = box.scrollHeight;
        logAutoScrolling = false;
      });
    }
  }

  function refresh() {
    if (!hasBridge() || document.hidden || activeDrags > 0 || inflight > 0) return;
    ctl('status', false).then(function (r) {
      if (activeDrags > 0 || inflight > 0) return;
      if (r.errno === 0 && r.stdout) renderStatus(parseKV(r.stdout));
    });
    var box = $('consoleBox');
    if (consoleMode === 'logs' && box && !box.classList.contains('hidden')) {
      ctl('logs', false).then(function (r) {
        if (consoleMode !== 'logs' || box.classList.contains('hidden')) return;
        if (r.errno === 0) renderLogText(r.stdout || '暂无日志', false);
      });
    }
  }

  function bindEvents() {
    // 手动模式功率滑块
    sliders.manualPower = createSlider(
      'manualPowerSlider', 'manualPower',
      function (v) { $('manualPowerVal').textContent = v + ' W'; },
      function (v) {
        ctl('set_manual_power ' + v, true).then(function () {
          toast('上限 ' + v + 'W');
        });
      }
    );

    // 手动模式温控双联动滑块（强制 >= 2°C 差值）
    function syncTemp(changed) {
      var ts = sliders.tempStop.get();
      var tr = sliders.tempResume.get();
      if (changed === 'stop' && tr > ts - 2) {
        tr = Math.max(30, ts - 2);
        sliders.tempResume.set(tr, true);
      } else if (changed === 'resume' && ts < tr + 2) {
        ts = Math.min(55, tr + 2);
        sliders.tempStop.set(ts, true);
      }
      $('tempStopVal').textContent = ts + ' °C';
      $('tempResumeVal').textContent = tr + ' °C';
    }
    function commitTemp() {
      var ts = sliders.tempStop.get();
      var tr = sliders.tempResume.get();
      ctl('set_temp ' + ts + ' ' + tr, true).then(function () {
        toast('停充 ' + ts + '°C / 恢复 ' + tr + '°C');
      });
    }
    sliders.tempStop = createSlider('tempStopSlider', 'temp', function () { syncTemp('stop'); }, commitTemp);
    sliders.tempResume = createSlider('tempResumeSlider', 'temp', function () { syncTemp('resume'); }, commitTemp);

    // 独立电量上限双联动滑块（强制 >= 3% 差值）
    function syncSoc(changed) {
      var ss = sliders.socStop.get();
      var sr = sliders.socResume.get();
      if (changed === 'stop' && sr > ss - 3) {
        sr = Math.max(2, ss - 3);
        sliders.socResume.set(sr, true);
      } else if (changed === 'resume' && ss < sr + 3) {
        ss = Math.min(98, sr + 3);
        sliders.socStop.set(ss, true);
      }
      $('socStopVal').textContent = ss + ' %';
      $('socResumeVal').textContent = sr + ' %';
    }
    function commitSoc() {
      var ss = sliders.socStop.get();
      var sr = sliders.socResume.get();
      ctl('set_soc ' + ss + ' ' + sr, true).then(function () {
        toast('停充 ' + ss + '% / 恢复 ' + sr + '%');
      });
    }
    sliders.socStop = createSlider('socStopSlider', 'soc', function () { syncSoc('stop'); }, commitSoc);
    sliders.socResume = createSlider('socResumeSlider', 'soc', function () { syncSoc('resume'); }, commitSoc);

    // 低电防锁容阈值滑块
    sliders.pssSoc = createSlider(
      'pssSocSlider', 'pss',
      function (v) { $('pssSocVal').textContent = v + ' %'; },
      function (v) {
        ctl('set_pss ' + state.pss_mode + ' ' + v, true).then(function () {
          toast('阈值 ' + v + '%');
        });
      }
    );

    $('pssSocEditBtn').addEventListener('click', function () {
      var wrap = $('pssSocSliderWrap');
      var opening = wrap.classList.contains('hidden');
      wrap.classList.toggle('hidden', !opening);
      $('pssSocEditBtn').textContent = opening ? '收起' : '调整';
      if (opening) {
        requestAnimationFrame(function () { sliders.pssSoc.refreshLayout(); });
      }
    });

    window.addEventListener('resize', function () {
      Object.keys(sliders).forEach(function (k) { sliders[k].refreshLayout(); });
    });

    $('resumeNowBtn').addEventListener('click', function () {
      ctl('resume_now', true).then(function () {
        toast('已立即解除停充');
        refresh();
      });
    });

    $('startSvcBtn').addEventListener('click', function () {
      var btn = $('startSvcBtn');
      btn.disabled = true;
      btn.textContent = '启动中...';
      ctl('init_runtime', true).then(function () {
        btn.disabled = false;
        btn.textContent = '一键启动';
        toast('已启动后台服务');
        refresh();
      });
    });

    // 4 档模式互斥切换
    document.querySelectorAll('#profileGrid .prof-btn').forEach(function (btn) {
      btn.addEventListener('click', function () {
        var p = btn.getAttribute('data-profile');
        renderProfile(p);
        ctl('set_profile ' + p, true).then(function () {
          toast(btn.querySelector('strong').textContent);
          refresh();
        });
      });
    });

    $('tempStopEn').addEventListener('change', function () {
      var on = $('tempStopEn').checked ? 1 : 0;
      setBoxEnabled('tempStopBox', !!on);
      ctl('set_temp_enable ' + on, true).then(function () {
        toast(on ? '已开启' : '已关闭');
      });
    });
    var smEnEl = $('smoothEn');
    if (smEnEl) {
      smEnEl.addEventListener('change', function () {
        var on = smEnEl.checked ? 1 : 0;
        ctl('set_smooth ' + on, true).then(function () {
          toast(on ? '已开启平滑控温' : '已关闭平滑控温（固定峰值）');
          refresh();
        });
      });
    }
    $('screenThermEn').addEventListener('change', function () {
      var on = $('screenThermEn').checked ? 1 : 0;
      ctl('set_screen_therm_relax ' + on, true).then(function () {
        toast(on ? '已开启亮屏放宽（保留本模块控温）' : '已恢复系统默认温控');
        refresh();
      });
    });
    $('thermRelaxEn').addEventListener('change', function () {
      var on = $('thermRelaxEn').checked ? 1 : 0;
      ctl('set_therm_relax ' + on, true).then(function () {
        toast(on ? '已关闭温控（风险自担）' : '已恢复温控保护');
        refresh();
      });
    });
    $('socStopEn').addEventListener('change', function () {
      var on = $('socStopEn').checked ? 1 : 0;
      setBoxEnabled('socStopBox', !!on);
      ctl('set_soc_enable ' + on, true).then(function () {
        toast(on ? '已开启' : '已关闭');
      });
    });
    $('freeppsEn').addEventListener('change', function () {
      var on = $('freeppsEn').checked ? 1 : 0;
      ctl('set_freepps ' + on, true).then(function () {
        toast(on ? '已开启，拔插生效' : '已关闭');
        refresh();
      });
    });
    $('unlockEn').addEventListener('change', function () {
      var on = $('unlockEn').checked ? 1 : 0;
      renderPssMode(state.pss_mode);
      ctl('set_unlock ' + on, true).then(function () {
        toast(on ? '已开启' : '已关闭');
        refresh();
      });
    });
    $('cloudEn').addEventListener('change', function () {
      var on = $('cloudEn').checked ? 1 : 0;
      ctl('set_cloud ' + on, true).then(function () {
        toast(on ? '已开启' : '已关闭');
      });
    });

    document.querySelectorAll('#pssSeg .seg-btn').forEach(function (btn) {
      btn.addEventListener('click', function () {
        var m = btn.getAttribute('data-pss');
        renderPssMode(m);
        ctl('set_pss ' + m + ' ' + sliders.pssSoc.get(), true).then(function () {
          toast('已切换');
          refresh();
        });
      });
    });

    $('csvLogEn').addEventListener('change', function () {
      var on = $('csvLogEn').checked ? 1 : 0;
      $('csvCountChip').className = 'state-chip' + (on ? ' ok' : '');
      ctl('set_csv_log ' + on, true).then(function () {
        toast(on ? '已开启数据采集' : '已关闭数据采集');
        refresh();
      });
    });

    $('plotBtn').addEventListener('click', function () {
      var wrap = $('chartsWrap');
      var hint = $('chartHint');
      wrap.classList.remove('hidden');
      hint.textContent = '正在读取数据...';
      hint.classList.remove('hidden');
      $('chartSocWarn').classList.add('hidden');
      $('powerChartBlock').classList.add('hidden');
      $('tempChartBlock').classList.add('hidden');
      ctl('csv_plot', false).then(function (r) {
        renderCharts(r.errno === 0 ? r.stdout : '');
      });
    });

    $('clearCsvBtn').addEventListener('click', function () {
      ctl('clear_csv', true).then(function () {
        $('chartsWrap').classList.add('hidden');
        $('chartSocWarn').classList.add('hidden');
        $('csvCountChip').textContent = '0 点';
        toast('已清空实验数据');
        refresh();
      });
    });

    $('consoleBox').addEventListener('scroll', function () {
      if (consoleMode !== 'logs' || logAutoScrolling) return;
      var box = $('consoleBox');
      logPinBottom = (box.scrollHeight - box.scrollTop - box.clientHeight) <= 16;
    }, { passive: true });

    $('exportCsvBtn').addEventListener('click', function () {
      var box = $('consoleBox');
      consoleMode = 'export';
      box.classList.remove('hidden');
      box.textContent = '正在导出 CSV...';
      box.scrollTop = 0;
      ctl('export_csv', false).then(function (r) {
        if (consoleMode !== 'export') return;
        box.textContent = r.stdout || r.stderr || '导出失败';
        box.scrollTop = 0;
        toast(r.errno === 0 ? '已尝试导出至 Download' : '导出失败');
      });
    });

    $('checkBtn').addEventListener('click', function () {
      var box = $('consoleBox');
      consoleMode = 'check';
      box.classList.remove('hidden');
      box.textContent = '正在自检...';
      box.scrollTop = 0;
      ctl('self_check', false).then(function (r) {
        if (consoleMode !== 'check') return;
        box.textContent = r.stdout || r.stderr || '无输出';
        box.scrollTop = 0;
      });
    });
    $('logBtn').addEventListener('click', function () {
      var box = $('consoleBox');
      consoleMode = 'logs';
      logPinBottom = true;
      box.classList.remove('hidden');
      box.textContent = '正在读取...';
      ctl('logs', false).then(function (r) {
        if (consoleMode !== 'logs') return;
        renderLogText(r.stdout || r.stderr || '暂无日志', true);
      });
    });

    var ghLink = $('githubLink');
    if (ghLink) {
      ghLink.addEventListener('click', function (e) {
        if (!hasBridge()) return;
        e.preventDefault();
        var url = 'https://github.com/hanxi-p/BatteryChargeHelper';
        execCmd('am start --user 0 -a android.intent.action.VIEW -d ' + url).then(function (r) {
          if (r.errno !== 0) {
            try { window.open(url, '_blank'); } catch (_) {}
          }
        });
      });
    }
  }

  bindEvents();
  requestAnimationFrame(function () {
    Object.keys(sliders).forEach(function (k) { sliders[k].refreshLayout(); });
  });

  if (!hasBridge()) {
    $('bridgeBanner').classList.remove('hidden');
    return;
  }
  refresh();
  setInterval(refresh, 4000);
})();
