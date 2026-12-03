/* 播放信息条：播放线路 / 播放节点 / 分辨率
   只读 ui.js 已有的全局状态，不改动任何播放逻辑。
   线路少于 2 条时旧 linebox 会隐藏，这块始终显示，不留空白。 */
(function () {
  'use strict';
  var $ = function (id) { return document.getElementById(id); };
  if (!$('pbar')) return;

  // ui.js 里 curLines 是 var，但 sources/current/hls 是顶层 let，
  // 不挂在 window 上；用 Function 在全局词法环境里取值，缺变量也不报错。
  var cache = {};
  function g(name) {
    if (!(name in cache)) {
      cache[name] = Function('return typeof ' + name + ' !== "undefined" ? ' + name + ' : undefined');
    }
    try { return cache[name](); } catch (e) { return undefined; }
  }

  function lines()   { return g('curLines') || []; }
  function lineIdx() { var v = g('curLine');   return typeof v === 'number' ? v : 0; }
  function epIdx()   { var v = g('currentEp'); return typeof v === 'number' ? v : 0; }
  function item()    { return g('current') || {}; }
  function srcs()    { return g('sources') || []; }
  function msArr()   { return g('lineMs') || []; }
  function resArr()  { return g('lineRes') || []; }
  function kbpsArr() { return g('lineKbps') || []; }
  function hlsObj()  { return g('hls') || null; }

  function playUrlNow() {
    var ls = lines(), i = lineIdx(), e = epIdx();
    return (ls[i] && ls[i][e] && ls[i][e].url) || '';
  }
  function hostOf(u) {
    if (!u) return '';
    try { return new URL(u, location.href).hostname; } catch (e) { return ''; }
  }
  function lineName(i) {
    var c = item();
    if (c.lineNames && c.lineNames[i]) return c.lineNames[i];
    return lines().length > 1 ? ('线路' + (i + 1)) : '主线路';
  }
  function srcName() {
    var c = item(), arr = srcs();
    for (var i = 0; i < arr.length; i++) if (arr[i].id === c.src) return arr[i].name;
    return c.src || '';
  }
  function grade(h) {
    if (h >= 2000) return '4K';
    if (h >= 1000) return '1080P';
    if (h >= 700)  return '720P';
    if (h >= 500)  return '480P';
    return '';
  }
  function qFromKbps(k) {
    if (!k) return '';
    if (k < 700) return '标清';
    if (k < 1800) return '高清';
    if (k < 3500) return '超清';
    return '4K';
  }
  function resMain() {
    var v = $('video');
    if (v && v.videoWidth && v.videoHeight) {
      return grade(v.videoHeight) || (v.videoWidth + '×' + v.videoHeight);
    }
    var i = lineIdx(), r = resArr()[i] || '';
    if (r) {
      var m = /(\d+)\s*x\s*(\d+)/i.exec(r);
      if (m) return grade(parseInt(m[2], 10)) || r;
      return r;
    }
    return qFromKbps(kbpsArr()[i] || 0) || '检测中…';
  }
  function resSub() {
    var v = $('video'), i = lineIdx();
    var k = kbpsArr()[i] || 0, r = resArr()[i] || '';
    if (v && v.videoWidth && v.videoHeight) {
      return '实际 ' + v.videoWidth + '×' + v.videoHeight + (k ? ' · ' + k + 'kbps' : ' · 单码率');
    }
    if (r) return '测得 ' + r + (k ? ' · ' + k + 'kbps' : '');
    if (k) return '约 ' + k + 'kbps';
    return '源站单码率';
  }

  /* ---- 节点切换：其它片源里也有这部片，就列出按钮直接切过去 ---- */
  var NODE_CACHE = {};   // key -> 已找到的 [{src, name, item}]
  var NODE_DONE = {};    // key -> 扫描是否结束
  var NODE_BUSY = {};
  var nodeSig = '';

  function normTitle(t) {
    return String(t || '').toLowerCase()
      .replace(/[\s:：·\-—_.,，。!！?？（）()【】\[\]《》]/g, '');
  }
  function sameTitle(a, b) {
    var x = normTitle(a), y = normTitle(b);
    if (!x || !y) return false;
    if (x === y) return true;
    return x.length >= 4 && y.length >= 4 && (x.indexOf(y) >= 0 || y.indexOf(x) >= 0);
  }
  function nodeKey(c) { return normTitle(c && c.title) + '|' + ((c && c.year) || ''); }

  // 单个源里搜同名影片；带超时，不能让一个挂掉的源拖住整排按钮
  function querySource(s, title) {
    return new Promise(function (resolve) {
      var u = '';
      try { if (typeof buildURL === 'function') u = buildURL(s, 1, title, ''); } catch (e) {}
      if (!u) return resolve(null);
      var ctrl = (typeof AbortController !== 'undefined') ? new AbortController() : null;
      var done = false;
      var tm = setTimeout(function () {
        if (done) return;
        done = true;
        if (ctrl) { try { ctrl.abort(); } catch (e) {} }
        resolve(null);
      }, 4500);
      var opt = { cache: 'no-store' };
      if (ctrl) opt.signal = ctrl.signal;
      fetch('/proxy?url=' + encodeURIComponent(u), opt)
        .then(function (r) {
          if (!r.ok) throw new Error('HTTP ' + r.status);
          return r.json();          // 服务端 /proxy 直接吐源站 JSON，不包一层
        })
        .then(function (j) {
          if (done) return;
          var list = (typeof flatten === 'function') ? (flatten(j, s.id) || []) : [];
          var hit = null;
          for (var i = 0; i < list.length; i++) {
            if (sameTitle(list[i].title, title)) { hit = list[i]; break; }
          }
          done = true; clearTimeout(tm);
          resolve(hit ? { src: s.id, name: s.name, item: hit } : null);
        })
        .catch(function () {
          if (done) return;
          done = true; clearTimeout(tm); resolve(null);
        });
    });
  }

  // 8 路并发、边查边出按钮；同一部片只扫一次
  function scanNodes() {
    var c = item();
    if (!c || !c.title) return;
    var key = nodeKey(c);
    if (key === nodeSig) return;
    nodeSig = key;
    if (NODE_CACHE[key] || NODE_BUSY[key]) return;
    NODE_BUSY[key] = true;
    NODE_CACHE[key] = [];
    var arr = srcs().filter(function (s) { return s.id !== c.src; });
    var idx = 0, active = 0, left = arr.length;
    if (!left) { NODE_DONE[key] = true; NODE_BUSY[key] = false; renderNodes(); return; }
    function next() {
      while (active < 8 && idx < arr.length) {
        var s = arr[idx++];
        active++;
        querySource(s, c.title).then(function (rec) {
          active--;
          if (rec && NODE_CACHE[key]) NODE_CACHE[key].push(rec);
          renderNodes();
          left--;
          if (left <= 0) { NODE_DONE[key] = true; NODE_BUSY[key] = false; }
          else next();
        });
      }
    }
    next();
  }

  function renderNodes() {
    var box = $('pbNodeOpts');
    if (!box) return;
    var c = item(), key = nodeKey(c);
    var list = NODE_CACHE[key] || [];
    var avail = list.filter(function (r) { return r.src !== c.src; });
    var sig = key + '#' + c.src + '#' +
              avail.map(function (r) { return r.src; }).join(',') + '#' +
              (NODE_DONE[key] ? 1 : 0);
    if (box.getAttribute('data-sig') === sig) return;
    box.setAttribute('data-sig', sig);
    box.innerHTML = '';
    if (!avail.length) {
      var n = document.createElement('span');
      n.className = 'pbar-note';
      n.textContent = NODE_DONE[key] ? '仅当前节点有此片' : '检测其它节点…';
      box.appendChild(n);
      return;
    }
    avail.forEach(function (r) {
      var b = document.createElement('button');
      b.className = 'pbar-opt';
      b.textContent = r.name;
      b.title = '切到 ' + r.name + ' 播同一部片';
      b.onclick = function () { switchNode(r); };
      box.appendChild(b);
    });
    if (!NODE_DONE[key]) {
      var m = document.createElement('span');
      m.className = 'pbar-note';
      m.textContent = '检测中…';
      box.appendChild(m);
    }
  }

  function switchNode(rec) {
    var ep = epIdx();
    try {
      openPlayer(rec.item);        // 内部会重置到第 1 集
      var ls = lines(), i = lineIdx();
      var max = (ls[i] || []).length - 1;
      if (max >= 0 && ep > 0) play(Math.min(ep, max));  // 尽量回到原来那一集
      renderNodes();
    } catch (e) {}
  }

  function render() {
    var ls = lines(), i = lineIdx();

    // 1) 播放线路
    $('pbLine').textContent = lineName(i) + (ls.length > 1 ? '  ' + (i + 1) + '/' + ls.length : '');
    var lo = $('pbLineOpts'), sig = ls.length + '#' + i;
    if (lo.getAttribute('data-sig') !== sig) {
      lo.setAttribute('data-sig', sig);
      lo.innerHTML = '';
      if (ls.length > 1) {
        ls.forEach(function (_, j) {
          var b = document.createElement('button');
          b.className = 'pbar-opt' + (j === i ? ' on' : '');
          b.textContent = lineName(j) || ('线路' + (j + 1));
          b.onclick = function () { if (typeof switchLine === 'function') switchLine(j); };
          lo.appendChild(b);
        });
      }
    }

    // 2) 播放节点：真实播放地址的主机名 + 测速延迟 + 来源片源
    $('pbNode').textContent = hostOf(playUrlNow()) || '—';
    var ms = msArr()[i];
    var ping = ms === undefined ? '测速中' : (ms > 0 ? '⚡ ' + ms + 'ms' : '直连');
    var sn = srcName();
    $('pbPing').textContent = ping + (sn ? ' · 来自 ' + sn : '');
    renderNodes();
    scanNodes();

    // 3) 分辨率：优先 video 实际宽高；多码率时给档位按钮
    $('pbRes').textContent = resMain();
    var h = hlsObj(), lv = $('pbResOpts');
    var levels = (h && h.levels) ? h.levels : [];
    var lvsig = levels.length + '#' + (h ? h.currentLevel : '-') + '#' + resSub();
    if (lv.getAttribute('data-sig') !== lvsig) {
      lv.setAttribute('data-sig', lvsig);
      lv.innerHTML = '';
      if (levels.length > 1) {
        var auto = document.createElement('button');
        auto.className = 'pbar-opt' + (h.autoLevelEnabled ? ' on' : '');
        auto.textContent = '自动';
        auto.onclick = function () { try { h.currentLevel = -1; } catch (e) {} };
        lv.appendChild(auto);
        levels.forEach(function (L, k) {
          var hh = L.height || 0;
          var b = document.createElement('button');
          b.className = 'pbar-opt' + (h.currentLevel === k ? ' on' : '');
          b.textContent = grade(hh) || (hh ? hh + 'P' : ('档位' + (k + 1)));
          b.onclick = function () { try { h.currentLevel = k; } catch (e) {} };
          lv.appendChild(b);
        });
      } else {
        var note = document.createElement('span');
        note.className = 'pbar-note';
        note.textContent = resSub();
        lv.appendChild(note);
      }
    }
  }

  var v = $('video');
  if (v) {
    v.addEventListener('loadedmetadata', render);
    v.addEventListener('resize', render);
  }
  render();
  setInterval(render, 700);   // 线路切换 / 测速回来 / 起播都会反映出来
})();
