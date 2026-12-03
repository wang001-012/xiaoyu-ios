
const SOURCES_URL = '/sources.json';        // 和 App 用同一份清单

let sources = [], activeSource = null, page = 1, items = [], loading = false;
let current = null, currentEp = 0;
// 一级便签 + 对应的一堆源站分类名（各站叫法不一样，中文别名都塞进来）
var GROUPS = [
  { key: '全部', subs: [] },
  { key: '电影', subs: ['动作片','喜剧片','爱情片','科幻片','恐怖片','剧情片','战争片',
                        '动画电影','动画片','灾难片','悬疑片','犯罪片','奇幻片','惊悚片',
                        '家庭片','古装片','历史片','短片','邵氏电影','Netflix电影'] },
  { key: '电视剧', subs: ['国产剧','大陆剧','港剧','港澳剧','香港剧','台剧','台湾剧',
                          '韩剧','韩国剧','日剧','日本剧','欧美剧','美国剧','泰剧','泰国剧',
                          '马泰剧','海外剧','其他剧','港台剧','内地剧','Netflix自制剧'] },
  { key: '综艺', subs: ['大陆综艺','日韩综艺','港台综艺','欧美综艺'] },
  { key: '动漫', subs: ['国产动漫','中国动漫','日韩动漫','日本动漫','欧美动漫','港台动漫',
                        '海外动漫','动画片','动画电影','动漫片','动漫电影','漫剧','AI漫剧','有声动漫'] },
  { key: '纪录片', subs: ['纪录片','记录片'] },
  { key: '短剧', subs: ['短剧','爽文短剧','ai短剧','擦边短剧','反转爽剧','女频恋爱',
                        '古装仙侠','年代穿越','脑洞悬疑','现代都市'] },
  { key: '其他', subs: ['伦理','三级','里番','写真','两性','擦边'] }
];

var activeGroup = '全部';   // 一级便签
var activeSub = '';         // 二级子分类（'' = 全部）
var srcCats = {};           // srcId -> [{id,name}]，按源缓存
var subList = [];           // 当前源、当前一级组下真实存在的子分类

// 这些分类不往导航里放（三级片/里番之类），归到「其他」自然就被过滤掉
var CAT_BLACK = ['伦理', '三级', '里番', '写真', '两性', '擦边'];

function isBlackCat(name) {
  var t = name || '';
  for (var i = 0; i < CAT_BLACK.length; i++) {
    if (t.indexOf(CAT_BLACK[i]) >= 0) return true;
  }
  return false;
}

// 把源站的 type_name 归到一级组
function groupOf(name) {
  var t = name || '';
  if (!t) return '其他';
  if (isBlackCat(t)) return '其他';
  for (var i = 1; i < GROUPS.length; i++) {
    // 「电影」「电视剧」「综艺」这种一级名本身也要认
    if (GROUPS[i].key === t) return GROUPS[i].key;
    if (GROUPS[i].subs.indexOf(t) >= 0) return GROUPS[i].key;
  }
  if (t.indexOf('综艺') >= 0) return '综艺';
  if (t.indexOf('动漫') >= 0 || t.indexOf('动画') >= 0 || t.indexOf('漫剧') >= 0) return '动漫';
  if (t.indexOf('纪录') >= 0) return '纪录片';
  if (t.indexOf('短剧') >= 0 || t.indexOf('爽剧') >= 0) return '短剧';
  if (t.indexOf('电影') >= 0) return '电影';
  if (t.indexOf('剧') >= 0) return '电视剧';
  if (t.indexOf('片') >= 0) return '电影';
  return '其他';
}

// 当前源里这个子分类的 type_id
function catIdOf(name) {
  if (!name || !activeSource) return '';
  var arr = srcCats[activeSource] || [];
  for (var i = 0; i < arr.length; i++) {
    if (arr[i].name === name && arr[i].id) return arr[i].id;
  }
  return '';
}
let PROXY = false;        // 由 detectProxy() 决定：走 serve.py 的 /proxy 还是直连
let LOCAL = false;        // 本地版（App 内 127.0.0.1 服务）：m3u8 一律走 /hls 真代理

const $ = id => document.getElementById(id);

// iOS 11 / Safari 12 没有 Promise.allSettled，不补会整页白屏
if (!Promise.allSettled) {
  Promise.allSettled = function (list) {
    return Promise.all(Array.prototype.map.call(list, function (p) {
      return Promise.resolve(p).then(
        function (v) { return { status: 'fulfilled', value: v }; },
        function (e) { return { status: 'rejected', reason: e }; }
      );
    }));
  };
}

// ---------- 网络 ----------
// 资源站接口不返回 Access-Control-Allow-Origin，浏览器直连会被同源策略拦。
// 用 serve.py 起的服务自带 /proxy?url= 反代，探测到就走它。
async function detectProxy() {
  if (!/^https?:$/.test(location.protocol)) return false;
  try {
    const r = await fetch('/__alive', { cache: 'no-store' });
    const j = await r.json();
    PROXY = !!j.proxy;
    LOCAL = !!j.local;
  } catch (e) { PROXY = false; LOCAL = false; }
  return PROXY;
}

// ---------- 服务心跳：a-Shell 被挂起后，切回来能自动恢复 ----------
// iOS 会在切到别的 App 时挂起 a-Shell，本地服务随之停止。
// 这里每隔几秒探一次，一旦服务恢复就自动刷新页面，不用手动操作。
var _aliveTimer = null;
var _aliveMiss = 0;
function startAliveWatch() {
  if (_aliveTimer) return;
  _aliveTimer = setInterval(function () {
    fetch('/__alive', { cache: 'no-store', credentials: 'same-origin' })
      .then(function (r) { return r.json(); })
      .then(function (d) {
        if (d && d.ok) {
          _aliveMiss = 0;
          // 之前断过、现在恢复了：自动刷新，用户不用手动操作
          if (window.__fpWasOffline) {
            window.__fpWasOffline = false;
            location.reload();
          }
        }
      })
      .catch(function () {
        _aliveMiss++;
        if (_aliveMiss >= 2) window.__fpWasOffline = true;  // 连续两次失败才算断
      });
  }, 4000);   // 持续监测，服务中途挂起也能发现
}

// ---------- 离线缓存（Service Worker）----------
// iOS 上 a-Shell 被挂起时本地服务会停，SW 把页面存到手机，
// 这样服务停了也能翻页、看列表。
startAliveWatch();

if ('serviceWorker' in navigator) {
  try {
    navigator.serviceWorker.register('/sw.js', { scope: '/' }).catch(function () {});
  } catch (e) {}
}

// ---------- 本地数据缓存 ----------
// 页面每次跳转都是整页重载，内存缓存会全部丢失，所以存一份到 localStorage：
// 进页面先用上次的数据秒开，再后台静默更新。
var LS_PREFIX = 'fp_c_';
function lsGet(key) {
  try {
    var raw = localStorage.getItem(LS_PREFIX + key);
    if (!raw) return null;
    var o = JSON.parse(raw);
    return o && typeof o.t === 'number' ? o : null;
  } catch (e) { return null; }
}
function lsSet(key, val) {
  try {
    localStorage.setItem(LS_PREFIX + key, JSON.stringify({ t: Date.now(), v: val }));
    // 顺手清理超过 3 天的旧键，避免越积越多
    if (Math.random() < 0.05) {
      var now = Date.now();
      for (var i = localStorage.length - 1; i >= 0; i--) {
        var k = localStorage.key(i);
        if (!k || k.indexOf(LS_PREFIX) !== 0) continue;
        try {
          var o = JSON.parse(localStorage.getItem(k));
          if (o && now - o.t > 3 * 86400000) localStorage.removeItem(k);
        } catch (e) { localStorage.removeItem(k); }
      }
    }
  } catch (e) {}
}

// 榜单缓存前先瘦身：原对象带完整剧集列表，动辄 3MB，
// 写 localStorage 反而卡。只留渲染和首集播放要用的字段。
function slimShelfItem(it) {
  var lines = [];
  if (it.lines && it.lines.length) {
    lines = [it.lines[0].slice(0, 40)];
  }
  return {
    id: it.id, title: it.title, year: it.year, poster: it.poster,
    remark: it.remark, cat: it.cat, src: it.src, tid: it.tid,
    score: it.score || 0, hits: it.hits || 0, time: it.time || '',
    lines: lines,
    lineNames: it.lineNames ? [it.lineNames[0]] : [],
    eps: it.eps ? it.eps.slice(0, 40) : []
  };
}
function slimShelves(shelves) {
  return (shelves || []).map(function (sh) {
    return {
      key: sh.key, title: sh.title, sub: sh.sub,
      list: (sh.list || []).slice(0, 12).map(slimShelfItem)
    };
  });
}

// 带缓存的接口请求：fresh 内直接用缓存，不给网络；
// 超过 fresh 但没到 stale 时，先返回缓存并后台刷新（由调用方决定是否使用）
async function fetchJSONCached(url, headers, freshMs, onFresh) {
  var key = 'u_' + url;
  var hit = lsGet(key);
  var now = Date.now();
  if (hit && now - hit.t < (freshMs || 300000)) {
    return hit.v;
  }
  var data = await fetchJSON(url, headers);
  lsSet(key, data);
  if (hit && onFresh) { try { onFresh(data); } catch (e) {} }
  return data;
}

async function fetchJSON(url, headers) {
  // 只有绝对地址的远程接口才走代理；sources.json 这种同源相对路径必须直连
  const isRemote = /^https?:\/\//i.test(url);
  const target = (PROXY && isRemote) ? '/proxy?url=' + encodeURIComponent(url) : url;
  const opt = (PROXY && isRemote) ? { cache: 'no-store' } : { headers: headers || {}, cache: 'no-store' };
  // 本地网络回源慢，给每个请求设上限，避免首页一直卡在「正在汇总各站榜单…」
  const ctl = typeof AbortController !== 'undefined' ? new AbortController() : null;
  if (ctl) opt.signal = ctl.signal;
  const timer = ctl ? setTimeout(function () { ctl.abort(); }, 20000) : null;
  let r;
  try { r = await fetch(target, opt); }
  finally { if (timer) clearTimeout(timer); }
  if (r.status === 401) {
    // cookie 过期就回登录页，别在页面上报个看不懂的错
    location.href = '/login.html?next=' + encodeURIComponent(location.pathname);
    throw new Error('登录已过期');
  }
  if (!r.ok) throw new Error('HTTP ' + r.status);
  const text = await r.text();
  try {
    return JSON.parse(text);
  } catch (e) {
    // 有的站返回 GBK，直连模式下浏览器会乱码，这里给个明确提示
    throw new Error('返回不是 JSON（可能是 GBK 编码或需要代理）');
  }
}

// ---------- 启动 ----------
async function boot(mode) {
  PAGE_MODE = (mode === 'lib') ? 'lib' : 'rec';

  // 左侧导航点分类进来：?cat=电影 / ?cat=综艺；
  // pianku/<slug>.html 固定入口页用 __PRESET 预置分类，优先于 query
  var P0 = window.__PRESET || null;
  var c0 = null;
  if (P0 && P0.cat) c0 = String(P0.cat);
  else {
    var cm = location.search.match(/[?&]cat=([^&]*)/);
    if (cm) c0 = decodeURIComponent(cm[1]);
  }
  if (c0) {
    for (var gi = 0; gi < GROUPS.length; gi++) {
      if (GROUPS[gi].key === c0) { activeGroup = c0; break; }
    }
    // 兼容旧的「剧集」写法
    if (activeGroup === '全部' && c0 === '剧集') activeGroup = '电视剧';
  }
  window.__SRC0 = (P0 && P0.src) || (function () {
    var sm = location.search.match(/[?&]src=([^&]*)/);
    return sm ? decodeURIComponent(sm[1]) : '';
  })();
  await detectProxy();
  try {
    const bundle = await fetchJSON(SOURCES_URL);
    sources = (bundle.sources || []).filter(s => s.enabled);
    // ?src=xxx 或 __PRESET.src：进页就锁定某个节点
    if (window.__SRC0) {
      for (var si = 0; si < sources.length; si++) {
        if (sources[si].id === window.__SRC0) { activeSource = window.__SRC0; break; }
      }
    }
  } catch (e) {
    $('ph').textContent = '源清单加载失败：' + e.message;
    return;
  }
  if (!sources.length) { $('ph').textContent = '没有启用的源'; return; }
  // 「其他」分类仅管理员可见：探测身份（不能用 fetchJSON，401 会跳管理登录页）
  await detectAdmin();
  applyAdminVisibility();
  // 非授权账号直接打开「其他」分类页：回片库
  if (!isAdminUser && /\/pianku\/qita\.html$/.test(location.pathname)) {
    location.replace('/index/pianku.html');
    return;
  }
  // 影片专属页 /index/pianku/<分类>/<源-vod_id>.html —— 按编号自动打开影片
  var mv = location.pathname.match(/\/pianku\/([a-z0-9]+)\/([A-Za-z0-9][A-Za-z0-9_-]*)\.html$/i);
  if (mv) openByCode(mv[2]);
  loadDisplay();
  bindSet();
  renderChips();
  renderGroups();
  applyLayout();
  if (PAGE_MODE === 'lib') {
    // 默认「全部」（聚合前几个通用源）；选了具体源才有准确的 type_id 做二级筛选。
    // 分类固定入口页（__PRESET.cat / ?cat=）没指定源时，聚合只拉前 6 源第一页
    // 再靠前端过滤，大类常被滤成空——自动落到第一个源，用 type_id 精准拉
    if (!activeSource && activeGroup !== '全部' && sources.length) {
      activeSource = sources[0].id;
      catTried.push(activeSource);
    }
    renderChips();
    loadCats(activeSource, function () {
      pickDefaultSub();
      renderSubs();
      applyLayout();
      loadPage();
    });
  } else {
    loadRec();
  }
  loadMe();
  loadSearchRec();

  // 从「我的」页点历史跳过来时，直接续播那一集
  var pm = location.search.match(/[?&]play=([^&]*)/);
  if (pm) {
    var pu = decodeURIComponent(pm[1]);
    var tm = location.search.match(/[?&]t=([^&]*)/);
    var cm = location.search.match(/[?&]c=([^&]*)/);
    var pe = parseOneLine(pu);
    if (pe.length) {
      var ptitle = tm ? decodeURIComponent(tm[1]) : '继续播放';
      var pcover = cm ? decodeURIComponent(cm[1]) : '';
      setTimeout(function () {
        openPlayer({ title: ptitle, poster: pcover, lines: [pe], eps: pe });
      }, 250);
    }
  }
}

// 分类靠每个条目的 type_name 本地判定，不依赖源站的 t 参数
// （实测 apibdzy / wujinapi 的 t 参数一律返回 0 条，只能本地过滤）
function matchCat(typeName) {
  // 「其他」组仅授权账号可见：其它账号「全部」网格也一律滤掉
  if (activeGroup === '全部') return isAdminUser || groupOf(typeName) !== '其他';
  if (groupOf(typeName) !== activeGroup) return false;
  if (activeSub && activeSub !== '全部') {
    var t = typeName || '';
    return t === activeSub || t.indexOf(activeSub) >= 0;
  }
  return true;
}

function renderGroups() {
  var box = $('groups');
  if (!box) return;
  box.innerHTML = '';
  GROUPS.forEach(function (g) {
    if (g.key === '其他' && !isAdminUser) return;   // 仅 1292243215 可见
    var a = document.createElement('a');
    a.className = 'gtab' + (activeGroup === g.key ? ' on' : '');
    a.textContent = g.key;
    a.onclick = function () {
      if (activeGroup === g.key) return;
      // 点顶部一级分类 = 真实跳转到该分类的目录页（网址与侧边栏完全一致）；
      // 当前选中的节点通过 ?src= 带过去，保持筛选连续
      var dest = g.key === '全部' ? '/index/pianku.html'
                                  : '/index/pianku/' + CAT_SLUG[g.key] + '.html';
      var p = new URLSearchParams(location.search);
      if (activeSource) p.set('src', activeSource); else p.delete('src');
      p.delete('cat');
      var qs = p.toString();
      location.href = dest + (qs ? '?' + qs : '');
    };
    box.appendChild(a);
  });
}

// 选一级后默认落到它的第一个真实子分类，这样点「综艺」就有内容，
// 而不是拿空 t 去过滤一堆不相干的片
function pickDefaultSub() {
  subList = [];
  if (activeGroup === '全部' || !activeSource) return;
  var arr = srcCats[activeSource] || [];
  var want = [];
  GROUPS.forEach(function (g) { if (g.key === activeGroup) want = g.subs; });
  arr.forEach(function (c) {
    // 一级名本身（「电视剧」「电影」）是父分类，t=2 这种拉不到数据，只当分组名用
    if (c.name === activeGroup) return;
    // 「其他」组：宽松收集所有黑名单相关分类（伦理/三级/里番/写真/两性/擦边
    // 及各源衍生名「港台三级」「两性课堂」等），黑名单不再从子分类里排除
    if (activeGroup === '其他') {
      if (isBlackCat(c.name) || c.name.indexOf('其他') >= 0) subList.push(c);
      return;
    }
    if (want.indexOf(c.name) >= 0 && !isBlackCat(c.name)) subList.push(c);
  });
  // 默认停在「全部」，内容由 loadPage 并发拉前几个子类凑出来
  activeSub = '';
}

function renderSubs() {
  var box = $('subs');
  if (!box) return;
  box.innerHTML = '';
  if (activeGroup === '全部' || !subList.length) {
    box.style.display = 'none';
    return;
  }
  box.style.display = 'flex';

  var all = { name: '', label: '全部' };
  var list = [all].concat(subList.map(function (c) { return { name: c.name, label: c.name }; }));
  list.forEach(function (it) {
    var d = document.createElement('div');
    d.className = 'chip' + ((activeSub || '') === it.name ? ' on2' : '');
    d.textContent = it.label;
    d.onclick = function () {
      if (activeSub === it.name) return;
      activeSub = it.name;
      items = []; page = 1; $('grid').innerHTML = '';
      renderSubs();
      loadPage();
    };
    box.appendChild(d);
  });
}

// 拉某个源的分类表（服务端按源缓存，各站 type_id 不统一，必须现取）
function loadCats(sid, cb) {
  if (!sid) { if (cb) cb(); return; }
  if (srcCats[sid]) { if (cb) cb(); return; }
  fetch('/api/cats?src=' + encodeURIComponent(sid), { cache: 'no-store' })
    .then(function (r) { return r.json(); })
    .then(function (d) { srcCats[sid] = (d && d.cats) || []; if (cb) cb(); })
    .catch(function () { srcCats[sid] = []; if (cb) cb(); });
}

function renderChips() {
  const box = $('chips');
  box.innerHTML = '';

  // 「全部」：不指定源，聚合前几个通用源一起拉
  var allChip = document.createElement('div');
  allChip.className = 'chip allchip' + (activeSource === null ? ' on' : '');
  allChip.textContent = '全部';
  allChip.onclick = function () {
    if (activeSource === null && activeGroup === '全部') return;
    activeSource = null;
    // 分类页里点「全部」节点：分类与子分类筛选全部保留（聚合拉全类型再
    // matchCat 过滤，滤成空由 tryNextCatSource 兜底），只换节点不重置筛选
    catTried = [];
    manualAll = true;   // 用户主动选「全部」节点，聚合滤空时提示而不是自动切走
    items = []; page = 1; $('grid').innerHTML = '';
    renderChips();
    renderGroups();
    renderSubs();
    applyLayout();
    loadPage();
  };
  box.appendChild(allChip);

  sources.forEach(s => {
    const d = document.createElement('div');
    d.className = 'chip' + (activeSource === s.id ? ' on' : '');
    // 专区源给个徽标，一眼看出哪几个是高画质
    var badge = '';
    if (s.listPath.indexOf('t=62') >= 0) badge = '<i class="cb4k">4K</i>';
    else if (s.listPath.indexOf('&t=') >= 0) badge = '<i class="cbhd">HD</i>';
    d.innerHTML = esc(s.name) + badge;
    d.onclick = () => {
      activeSource = (activeSource === s.id) ? null : s.id;
      items = []; page = 1; $('grid').innerHTML = '';
      activeSub = '';
      subList = [];
      catTried = [];
      manualAll = false;
      renderChips();
      loadCats(activeSource, function () {
        pickDefaultSub();
        renderSubs();
        loadPage();
      });
    };
    box.appendChild(d);
  });
}

// ---------- 列表 ----------
function buildURL(src, p, kw, tid) {
  let path = src.listPath.replace('{page}', p);
  if (kw) {
    path = path.replace('{kw}', encodeURIComponent(kw));
  } else {
    // 没有关键词就把 wd 整段摘掉，有的 CMS 把空 wd 当查询条件会返回 0 条
    path = path.replace('&wd={kw}', '').replace('?wd={kw}', '').replace('{kw}', '');
  }
  path = path.replace('&t={cat}', '').replace('?t={cat}', '').replace('{cat}', '');
  // 按真实 type_id 拉某一类（苹果CMS 的 t 参数，id 每个站都不一样，得从数据里现取）
  if (tid) path += (path.indexOf('?') >= 0 ? '&' : '?') + 't=' + tid;
  return path.startsWith('http') ? path : src.base + path;
}

// 一级分类 → 网址目录（与侧边栏分类一一对应）
var CAT_SLUG = { '电影': 'dianying', '电视剧': 'dianshiju', '综艺': 'zongyi',
                 '动漫': 'dongman', '纪录片': 'jilupian', '短剧': 'duanju',
                 '其他': 'qita' };

// 「其他」分类仅账号 1292243215 可见（服务端按用户名判定，前端无法伪造）
var isAdminUser = false;
function detectAdmin() {
  // 按登录账号判定；未登录/其它账号 allow=false
  return fetch('/api/can-qita', { cache: 'no-store' })
    .then(function (r) { return r.json(); })
    .then(function (d) { isAdminUser = !!(d && d.allow); })
    .catch(function () { isAdminUser = false; });
}
function applyAdminVisibility() {
  [].slice.call(document.querySelectorAll('a[href*="pianku/qita.html"]')).forEach(function (a) {
    a.style.display = isAdminUser ? '' : 'none';
  });
}

// 影片专属页地址：/index/pianku/<分类>/<源-vod_id>.html，编号全局唯一
function movieUrlOf(item) {
  try {
    if (!item || !item.src || item.id === undefined || item.id === '') return '';
    var slug = CAT_SLUG[groupOf(item.cat)] || '';
    return (slug ? '/index/pianku/' + slug + '/' : '/index/pianku/') +
           item.src + '-' + item.id + '.html';
  } catch (e) { return ''; }
}

// 从编号打开影片：编号 = <源id>-<vod_id>，用该源的 detail 接口精确拉取。
// 错误走 toast：ph 会被后续 loadPage 的加载文案覆盖
function openByCode(code) {
  var i = code.indexOf('-');
  if (i <= 0) { try { toast('影片编号无效：' + code); } catch (e) {} return; }
  var srcId = code.slice(0, i), vodId = code.slice(i + 1);
  var s = null;
  for (var k = 0; k < sources.length; k++) if (sources[k].id === srcId) s = sources[k];
  if (!s) { try { toast('影片编号无效：源 ' + srcId + ' 不存在或已停用'); } catch (e) {} return; }
  var u = buildURL(s, 1, '', '');
  u += (u.indexOf('?') >= 0 ? '&' : '?') + 'ids=' + encodeURIComponent(vodId);
  fetchJSON(u, s.headers).then(function (j) {
    var list = flatten(j, s.id) || [];
    if (!list.length) { try { toast('影片编号无效：影片不存在或已下架'); } catch (e) {} return; }
    // 「其他」组影片仅授权账号可看：其它账号当它不存在
    if (!isAdminUser && groupOf(list[0].cat) === '其他') {
      try { toast('影片编号无效：影片不存在或已下架'); } catch (e) {}
      return;
    }
    openPlayer(list[0]);
  }).catch(function (e) {
    try { toast('影片编号加载失败：' + (e.message || e)); } catch (e2) {}
  });
}

// 片库/分类页：把当前分类与节点写进地址栏（replaceState，不产生历史项）。
// 网址目录与侧边栏一致：选中一级分类时地址切到 pianku/<slug>.html，
// 回到「全部」则回 pianku.html；收藏/分享出去的链接自带筛选状态
function syncUrl() {
  try {
    if (PAGE_MODE !== 'lib') return;
    if (location.pathname.indexOf('/sousuo.html') >= 0) return;   // 搜索页地址不归它管
    if (activeGroup === '其他' && !isAdminUser) activeGroup = '全部';   // 非授权账号禁止访问，双保险
    var p = new URLSearchParams(location.search);
    var base = location.pathname;
    if (activeGroup && CAT_SLUG[activeGroup]) {
      base = '/index/pianku/' + CAT_SLUG[activeGroup] + '.html';
      p.delete('cat');                    // 路径本身已表达分类
    } else if (activeGroup === '全部') {
      base = '/index/pianku.html';
      p.delete('cat');
    }
    if (activeSource) p.set('src', activeSource); else p.delete('src');
    var qs = p.toString();
    history.replaceState(null, '', base + (qs ? '?' + qs : ''));
  } catch (e) {}
}

// 分类页自动换源：当前源没返这个分类的数据就顺延下一个，最多试 4 个，
// 别让用户对着「这个源没返数据」的空页
var catTried = [];
var manualAll = false;   // 用户主动点「全部」节点时置 true：聚合滤空就提示，不自动切走
function tryNextCatSource() {
  if (PAGE_MODE !== 'lib' || !activeGroup || activeGroup === '全部') return;
  if (manualAll) {
    toast('「全部」节点聚合暂无「' + activeGroup + '」分类数据，选一个具体节点试试');
    return;
  }
  if (activeSource && catTried.indexOf(activeSource) < 0) catTried.push(activeSource);
  if (catTried.length >= 4) {
    toast('已试 ' + catTried.length + ' 个源都没有「' + activeGroup + '」数据，手动换个节点试试');
    return;
  }
  for (var i = 0; i < sources.length; i++) {
    var s = sources[i];
    if (catTried.indexOf(s.id) >= 0) continue;
    catTried.push(s.id);
    activeSource = s.id;
    items = []; page = 1; $('grid').innerHTML = '';
    renderChips();
    toast('「' + activeGroup + '」当前节点没数据，已切到「' + s.name + '」');
    loadCats(activeSource, function () { pickDefaultSub(); renderSubs(); applyLayout(); loadPage(); });
    return;
  }
}

async function loadPage() {
  if (loading) return;
  loading = true;
  syncUrl();

  // 第一页：先用本地缓存把上次这一屏秒出来，再后台更新
  var libKey = 'lib_' + (activeGroup || '全部') + '_' + (activeSub || '') + '_' + (activeSource || '');
  if (page === 1 && !items.length) {
    var libHit = lsGet(libKey);
    if (libHit && libHit.v && libHit.v.length) {
      items = libHit.v.slice();
      renderGrid(items);
      $('ph').style.display = 'none';
    }
  }

  $('ph').style.display = 'block';
  $('ph').textContent = page === 1 ? '正在聚合源站…' : '加载中…';

  // 没指定源时聚合前几个通用源就够，18 个源一起拉太慢
  const targets = activeSource ? sources.filter(s => s.id === activeSource)
                                : sources.slice(0, 6);

  // 要请求哪些 type_id：
  // 选了具体子分类 → 就那一个；选了某组但停在「全部」→ 并发拉该组前 3 个子分类
  var tids = [];
  if (activeSub && activeSub !== '全部') {
    var one = catIdOf(activeSub);
    if (one) tids = [one];
  } else if (activeGroup !== '全部' && subList.length) {
    subList.slice(0, 3).forEach(function (c) { if (c.id) tids.push(c.id); });
  }

  const jobs = [];
  targets.forEach(function (s) {
    if (tids.length) tids.forEach(function (t) { jobs.push({ s: s, t: t }); });
    else jobs.push({ s: s, t: '' });
  });

  let failed = 0;
  const results = await Promise.allSettled(jobs.map(async job => {
    try {
      const j = await fetchJSONCached(buildURL(job.s, page, null, job.t), job.s.headers, 300000);
      return flatten(j, job.s.id);
    } catch (e) {
      failed++;
      throw e;
    }
  }));

  let got = [];
  results.forEach(r => { if (r.status === 'fulfilled') got = got.concat(r.value); });

  // 按 标题+年份 去重
  const seen = new Set(items.map(i => i.title + '|' + (i.year || '')));
  const fresh = got.filter(i => !seen.has(i.title + '|' + (i.year || '')) && matchCat(i.cat));
  items = items.concat(fresh);
  renderGrid(fresh);

  $('ph').style.display = items.length ? 'none' : 'block';
  if (!items.length) {
    $('ph').textContent = PROXY
      ? '这个源没返数据，换个源试试'
      : '拉不到数据。资源站接口不返回跨域头，需要用 serve.py 起服务打开（见 README）';
  }
  $('more').style.display = fresh.length ? 'block' : 'none';
  if (page === 1 && items.length) { try { lsSet(libKey, items); } catch (e) {} }
  page++;
  loading = false;
  if (failed && items.length) console.warn(failed + ' 个源请求失败');

  // 分类入口页：聚合出来的内容被分类过滤成空时，自动顺延下一个源
  if (PAGE_MODE === 'lib' && !items.length && activeGroup && activeGroup !== '全部') {
    tryNextCatSource();
  }
}

// 递归找“像条目”的数组
function flatten(node, sid, out = []) {
  if (Array.isArray(node)) { node.forEach(v => flatten(v, sid, out)); return out; }
  if (node && typeof node === 'object') {
    const t = pick(node, ['vod_name', 'name', 'title']);
    const u = pick(node, ['vod_play_url', 'play_url', 'url', 'm3u8']);
    var L = parseLines(String(u));
    var LINES = L.lines.length ? L.lines : [[{ name: '正片', url: String(u) }]];
    var LNAMES = L.lines.length ? L.names : [''];
    if (t && u && String(u).includes('http')) {
      out.push({
        id: pick(node, ['vod_id', 'id']) || t,
        title: t,
        year: pick(node, ['vod_year', 'year']) || '',
        poster: pick(node, ['vod_pic', 'pic', 'poster', 'cover']) || '',
        remark: pick(node, ['vod_remarks', 'remarks', 'note']) || '',
        cat: pick(node, ['type_name', 'category', 'class']) || '',
        lines: LINES,
        lineNames: LNAMES,
        // 排榜用的三个信号，源站不一定给，缺了当 0
        tid: pick(node, ['type_id']) || '',
        src: sid,
        time: pick(node, ['vod_time', 'time']) || '',
        score: Number(pick(node, ['vod_score', 'score'])) || 0,
        hits: Number(pick(node, ['vod_hits', 'hits'])) || 0,
        // 详情：源站 ac=detail 本来就带这些，之前没取
        pubdate: pick(node, ['vod_pubdate', 'pubdate']) || '',
        area: pick(node, ['vod_area', 'area']) || '',
        lang: pick(node, ['vod_lang', 'lang']) || '',
        director: pick(node, ['vod_director', 'director']) || '',
        actor: pick(node, ['vod_actor', 'actor']) || '',
        tags: pick(node, ['vod_tag', 'vod_class', 'tag']) || '',
        blurb: pick(node, ['vod_blurb', 'blurb']) || '',
        content: pick(node, ['vod_content', 'content', 'vod_blurb', 'blurb']) || ''
      });
      out[out.length - 1].eps = out[out.length - 1].lines[0];
    }
    Object.values(node).forEach(v => flatten(v, sid, out));
  }
  return out;
}

function pick(o, keys) {
  for (const k of keys) if (o[k] != null && o[k] !== '') return String(o[k]);
  return '';
}

// 简介是 HTML（带 <p>、&nbsp;、&ldquo; 这类），转成纯文本再截断
function cleanHtml(raw) {
  var t = String(raw || '');
  if (!t) return '';
  t = t.replace(/<br\s*\/?>/gi, '\n')
       .replace(/<\/p>/gi, '\n')
       .replace(/<[^>]+>/g, '');
  t = t.replace(/&nbsp;/gi, ' ')
       .replace(/&ldquo;|&rdquo;/gi, '"')
       .replace(/&lsquo;|&rsquo;/gi, "'")
       .replace(/&mdash;/gi, '—')
       .replace(/&hellip;/gi, '…')
       .replace(/&quot;/gi, '"')
       .replace(/&apos;/gi, "'")
       .replace(/&lt;/gi, '<')
       .replace(/&gt;/gi, '>')
       .replace(/&amp;/gi, '&');
  t = t.replace(/[ \t\u00a0]+/g, ' ').replace(/\n{2,}/g, '\n').trim();
  return t;
}

// 演员/导演字段是逗号分隔，去掉空项和多余符号
function splitNames(raw, limit) {
  var arr = String(raw || '').split(/[,，\/、|]/).map(function (x) { return x.trim(); })
              .filter(function (x) { return x && x !== '-' && x !== '未知'; });
  var out = [];
  var seen = {};
  arr.forEach(function (x) {
    if (seen[x]) return;
    seen[x] = 1;
    out.push(x);
  });
  if (limit && out.length > limit) {
    return { text: out.slice(0, limit).join(' / '), more: out.length - limit };
  }
  return { text: out.join(' / '), more: 0 };
}

function parseOneLine(part) {
  part = (part || '').trim();
  if (!part) return [];
  if (part.indexOf('$') < 0 && part.indexOf('#') < 0) {
    return /^https?:/.test(part) ? [{ name: '正片', url: part }] : [];
  }
  return part.split('#').map(function (seg) {
    const p = seg.split('$');
    const url = (p[p.length - 1] || '').trim();
    const nm = p.length > 1 ? (p[0] || '').trim() : '';
    return { name: nm || '正片', url: url };
  }).filter(function (e) { return /^https?:/.test(e.url); });
}

// vod_play_url 用 $$$ 分线路，每条线路内用 # 分集，全部解析出来
// 有些站（最大/闪电的 4K 分类）把清晰度写在集名位置上：
//   HD$url1#4K$url2   —— 这是同一部片的两个清晰度，不是两集
var QTAG = /^(HD|SD|4K|8K|2K|2160P?|1080P?|720P?|480P?|蓝光|超清|高清|标清|原画)$/i;

function isQualityTag(s) { return QTAG.test(String(s || '').trim()); }

function parseLines(raw) {
  var out = [], names = [];
  (raw || '').split('$$$').forEach(function (part) {
    var eps = parseOneLine(part);
    if (!eps.length) return;
    var allQ = eps.length > 1 && eps.every(function (e) { return isQualityTag(e.name); });
    if (allQ) {
      eps.forEach(function (e) {
        out.push([{ name: '正片', url: e.url }]);
        names.push(String(e.name).toUpperCase());
      });
    } else {
      out.push(eps);
      names.push('');
    }
  });
  return { lines: out, names: names };
}

function renderGrid(list) {
  const g = $('grid');
  list.forEach(it => {
    const c = document.createElement('div');
    c.className = 'card';
    c.innerHTML = `
      <div class="poster">
        ${it.poster ? `<img src="${it.poster}" loading="lazy" onerror="this.style.display='none'">` : ''}
        ${it.remark ? `<div class="tag">${esc(it.remark)}</div>` : ''}
      </div>
      <div class="name">${esc(it.title)}</div>`;
    c.onclick = () => openPlayer(it);
    g.appendChild(c);
  });
}

function esc(s) { return String(s).replace(/[<>&"]/g, m => ({ '<': '&lt;', '>': '&gt;', '&': '&amp;', '"': '&quot;' }[m])); }

$('more').onclick = loadPage;

// ---------- 推荐页 ----------
// 榜单不是源站给的（三个源 hit 全是 0，score 大多也是 0），
// 只能自己算：评分 + 点击数 + 连载体量 + 更新新鲜度，四项加权。
let PAGE_MODE = 'rec';
let recData = null, recTime = 0, recLoading = false;
const REC_TTL = 180000;   // 三分钟内不重复拉

function tsOf(s) {
  if (!s) return 0;
  var t = Date.parse(String(s).replace(/-/g, '/'));
  return isNaN(t) ? 0 : t;
}

function classify(cat) {
  var t = cat || '';
  if (t.indexOf('综艺') >= 0) return '综艺';
  if (t.indexOf('动漫') >= 0 || t.indexOf('动画') >= 0) return '动漫';
  if (t.indexOf('剧') >= 0) return '剧集';
  return '电影';
}

function hotScore(it) {
  var s = 0;
  if (it.score > 0) s += it.score * 10;              // 0~100
  if (it.hits > 0) s += Math.log(it.hits + 1) / Math.LN10 * 12;
  s += Math.min(it.eps.length, 40) * 0.8;            // 集数多 = 连载中
  var t = tsOf(it.time);
  if (t) {
    var days = (Date.now() - t) / 86400000;
    if (days <= 1) s += 30;
    else if (days <= 3) s += 18;
    else if (days <= 7) s += 8;
  }
  return s;
}

function applyLayout() {
  var searching = searchMode;
  var isRec = (PAGE_MODE === 'rec') && !searching;
  var isLib = (PAGE_MODE === 'lib') && !searching;
  $('seg').classList.toggle('hide', searching);
  $('chips').style.display = isLib ? 'flex' : 'none';
  var gb = $('groups');
  if (gb) gb.style.display = isLib ? 'flex' : 'none';
  var sb = $('subs');
  if (sb) sb.style.display = (isLib && activeGroup !== '全部' && subList.length) ? 'flex' : 'none';
  $('rec').style.display = isRec ? 'block' : 'none';
  $('grid').style.display = isLib ? 'grid' : 'none';
  $('more').style.display = (isLib && items.length) ? 'block' : 'none';
  $('reslist').classList.toggle('on', searching);
  if (!searching) $('ph').style.display = (isLib && !items.length) ? 'block' : 'none';
}


// 非授权账号一律剔除「其他」分类内容，推荐/榜单/搜索共用
function filterQita(list) {
  if (isAdminUser) return list;
  return list.filter(function (i) { return groupOf(i.cat) !== '其他'; });
}

function dedupeItems(list) {
  // 同片多源重复。两层：先按标题+年份，再按标题
  // （不同源给同一部剧的更新时间文案不一样，光靠标题+年份会漏）
  var seen = {}, seen2 = [];
  var out = [];
  for (var n = 0; n < list.length; n++) {
    var i = list[n];
    var k = i.title + '|' + (i.year || '');
    if (seen[k]) continue;
    seen[k] = 1;
    if (seen2.indexOf(i.title) >= 0) continue;
    seen2.push(i.title);
    out.push(i);
  }
  return out;
}

// 加载失败时把服务端诊断结果直接显示在页面上（iOS 排查用）
function showLoadFailDiag() {
  var box = $('rec');
  box.innerHTML = '<div class="ph" style="text-align:left;line-height:1.9;padding:14px">' +
    '<b style="color:#ff9a5c">榜单拉不下来，正在诊断…</b></div>';
  fetch('/__diag', { cache: 'no-store' }).then(function (r) { return r.json(); }).then(function (d) {
    var lines = [];
    lines.push('<b style="color:#ff9a5c">榜单拉不下来</b>');
    lines.push('Python ' + (d.python || '?') + '　以下每个源是否连通：');
    (d.sources || []).forEach(function (s) {
      var mark = s.ok ? '<span style="color:#5be08a">✓</span>' : '<span style="color:#ff6b6b">✗</span>';
      var detail = s.ok ? (s.ms + 'ms') : (s.msg || '').slice(0, 60);
      lines.push(mark + ' ' + s.id + '　' + detail);
    });
    if (d.error) lines.push('<span style="color:#ff6b6b">' + d.error + '</span>');
    var anyOk = (d.sources || []).some(function (s) { return s.ok; });
    if (!anyOk) {
      lines.push('<br><b>所有源都连不上。</b>请在手机 设置 → a-Shell → 打开「无线数据」和「本地网络」，或改用 WiFi 重试。');
    } else {
      lines.push('<br>有源可用但仍为空，点刷新重试。');
    }
    box.innerHTML = '<div class="ph" style="text-align:left;line-height:1.9;padding:14px;font-size:12.5px">' + lines.join('<br>') + '</div>';
  }).catch(function (e) {
    var msg = String((e && e.message) || e);
    var hint = '本地服务连不上（a-Shell 可能被系统挂起了）。<br>' +
      '<b>切回 a-Shell，看窗口里服务是否还在跑</b>；<br>' +
      '如果退回了命令行，重新执行 <code>python3 start.py</code>，<br>再切回 Safari 下拉刷新。';
    if (/Load failed|Failed to fetch|NetworkError/i.test(msg)) {
      box.innerHTML = '<div class="ph" style="text-align:left;line-height:1.9;padding:14px;font-size:12.5px">' + hint + '</div>';
    } else {
      box.innerHTML = '<div class="ph" style="text-align:left;line-height:1.9;padding:14px;font-size:12.5px">' + hint +
        '<br><br><span style="color:#8b8b96">原始信息：' + msg.slice(0, 80) + '</span></div>';
    }
  });
}

async function loadRec(force) {
  if (recLoading) return;
  if (!force && recData && (Date.now() - recTime) < REC_TTL) { renderRec(recData); return; }

  // 先拿上一次的榜单秒开（跨整页跳转也有效），再去后台更新
  if (!force) {
    var cachedShelves = lsGet('rec_shelves');
    if (cachedShelves && cachedShelves.v && cachedShelves.v.length) {
      recData = cachedShelves.v;
      recTime = cachedShelves.t;
      renderRec(recData);
      for (var ci = 0; ci < recData.length; ci++) {
        if (recData[ci].key === 'hot') { renderHero(recData[ci].list); break; }
      }
    }
  }

  recLoading = true;
  if (!recData || !recData.length) {
    $('rec').innerHTML = '<div class="ph">正在汇总各站榜单…</div>';
  }

  var targets = sources.filter(function (s) { return s.enabled; }).slice(0, 4);
  var tasks = [];
  targets.forEach(function (s) {
    [1, 2].forEach(function (pg) {
      tasks.push(
        fetchJSON(buildURL(s, pg), s.headers)
          .then(function (j) { return flatten(j, s.id); })
          .catch(function () { return []; })
      );
    });
  });

  // 渐进式渲染：每完成一个源就刷一版，别让用户对着「聚合中」干等
  var got = [];
  var painted = false;
  await Promise.all(tasks.map(function (task) {
    return task.then(function (list) {
      got = got.concat(list || []);
      if (!painted && got.length) {
        painted = true;
        var first = filterQita(dedupeItems(got));
        recData = buildShelves(first);
        recTime = Date.now();
        recLoading = false;
        renderRec(recData);
        for (var k = 0; k < recData.length; k++) {
          if (recData[k].key === 'hot') { renderHero(recData[k].list); break; }
        }
      }
    });
  }));
  got = filterQita(dedupeItems(got));
  recData = buildShelves(got);
  recTime = Date.now();
  recLoading = false;
  try { lsSet('rec_shelves', slimShelves(recData)); } catch (e) {}
  if (!recData.length) {
    showLoadFailDiag();
    return;
  }
  renderRec(recData);
  for (var hi = 0; hi < recData.length; hi++) {
    if (recData[hi].key === 'hot') { renderHero(recData[hi].list); break; }
  }

  // 这几个站的"最新更新"流里电影极少（全是连载剧），
  // 用已经抓到的电影类 type_id 定向再拉一页补上，补完再刷一版
  var seenTid = {}, extra = [], srcMap = {};
  for (var n = 0; n < sources.length; n++) srcMap[sources[n].id] = sources[n];
  got.forEach(function (i) {
    if (classify(i.cat) !== '电影' || !i.tid) return;
    var k = i.src + '|' + i.tid;
    if (seenTid[k]) return;
    seenTid[k] = 1;
    var src = srcMap[i.src];
    if (!src) return;
    extra.push(
      fetchJSON(buildURL(src, 1, null, i.tid), src.headers)
        .then(function (j) { return flatten(j, i.src); })
        .catch(function () { return []; })
    );
  });
  if (!extra.length) return;

  var ex = await Promise.all(extra);
  var more = got.slice();
  ex.forEach(function (a) { more = more.concat(a); });
  more = filterQita(more);
  recData = buildShelves(dedupeItems(more));
  recTime = Date.now();
  renderRec(recData);
}

function buildShelves(list) {
  var shelves = [];
  if (!list.length) return shelves;

  var scored = list.map(function (i) { return { i: i, s: hotScore(i) }; });
  var hot = scored.slice().sort(function (a, b) { return b.s - a.s; })
                   .map(function (x) { return x.i; }).slice(0, 20);
  shelves.push({ key: 'hot', title: '今日热播', sub: '综合榜', list: hot });

  var fresh = list.slice().sort(function (a, b) { return tsOf(b.time) - tsOf(a.time); }).slice(0, 20);
  if (tsOf(fresh[0] && fresh[0].time)) {
    shelves.push({ key: 'new', title: '新上线', sub: '刚更新', list: fresh });
  }

  var groups = {};
  scored.forEach(function (x) {
    var c = classify(x.i.cat);
    (groups[c] = groups[c] || []).push(x);
  });
  ['电影', '剧集', '综艺', '动漫'].forEach(function (c) {
    var arr = groups[c];
    if (!arr || arr.length < 4) return;
    arr.sort(function (a, b) { return b.s - a.s; });
    shelves.push({
      key: c, title: c, sub: arr.length + ' 部',
      list: arr.map(function (x) { return x.i; }).slice(0, 20)
    });
  });
  return shelves;
}

// 首屏大图：用热播榜第一条做背景，后面 6 条做右下缩略图
function renderHero(list) {
  var box = $('hero');
  if (!box || !list || !list.length) return;
  var main = list[0];
  var thumbs = list.slice(1, 7);
  var bg = main.poster ? "background-image:url('" + main.poster.replace(/'/g, "%27") + "')" : '';

  var sub = [main.cat, main.remark, main.year].filter(Boolean).join(' · ');
  var html =
    '<div class="heroBg" style="' + bg + '"></div>' +
    '<div class="heroMask"></div>' +
    '<div class="heroInner">' +
      '<span class="heroTag">今日热播</span>' +
      '<div class="heroTitle">' + esc(main.title) + '</div>' +
      (sub ? '<div class="heroSub">' + esc(sub) + '</div>' : '') +
      '<button class="heroBtn" id="heroPlay">立即播放</button>' +
    '</div>';

  if (thumbs.length) {
    html += '<div class="heroThumbs">';
    thumbs.forEach(function (t, i) {
      html += '<div class="hthumb" data-i="' + i + '">' +
        (t.poster ? '<img src="' + esc(t.poster) + '" loading="lazy" onerror="this.style.display=\'none\'">' : '') +
        '<span>' + esc(t.title) + '</span></div>';
    });
    html += '</div>';
  }

  box.innerHTML = html;
  var btn = $('heroPlay');
  if (btn) btn.onclick = function () { openPlayer(main); };

  var nodes = box.querySelectorAll('.hthumb');
  for (var i = 0; i < nodes.length; i++) {
    (function (node, idx) {
      node.onclick = function () { openPlayer(thumbs[idx]); };
    })(nodes[i], i);
  }
}

function renderRec(shelves) {
  var box = $('rec');
  box.innerHTML = '';
  if (!shelves.length) {
    box.innerHTML = '<div class="ph">没拉到榜单数据，换个时间再试</div>';
    return;
  }
  shelves.forEach(function (sh) {
    var sec = document.createElement('section');
    sec.className = 'shelf';

    var hd = document.createElement('div');
    hd.className = 'shelfhd';
    hd.innerHTML = '<b>' + esc(sh.title) + '</b><span>' + esc(sh.sub) + '</span>';
    sec.appendChild(hd);

    var row = document.createElement('div');
    row.className = 'shelfrow';
    sh.list.forEach(function (it, idx) {
      var c = document.createElement('div');
      c.className = 'rcard';
      var rank = (sh.key === 'hot' && idx < 3)
        ? '<span class="rank rk' + (idx + 1) + '">' + (idx + 1) + '</span>' : '';
      c.innerHTML =
        '<div class="rposter">' +
          (it.poster ? '<img src="' + esc(it.poster) + '" loading="lazy" onerror="this.style.display=\'none\'">' : '') +
          rank +
          (it.remark ? '<span class="rtag">' + esc(it.remark) + '</span>' : '') +
        '</div>' +
        '<div class="rname">' + esc(it.title) + '</div>';
      c.onclick = function () { openPlayer(it); };
      row.appendChild(c);
    });
    sec.appendChild(row);
    box.appendChild(sec);
  });
}



// ---------- 搜索 ----------
let searchMode = false;

function toggleSearch(force) {
  var on = (force === undefined) ? !searchMode : force;
  searchMode = on;
  $('searchwrap').classList.toggle('on', on);
  $('sbtn').classList.toggle('on', on);
  var bar = document.querySelector('.bar');
  if (bar) bar.classList.toggle('searching', on);
  if (on) {
    setTimeout(function () { $('kw').focus(); }, 60);
    if (!items.length) {
      $('ph').style.display = 'block';
      $('ph').textContent = '输入片名回车搜索';
    }
  } else {
    $('kw').blur();
    $('kw').value = '';
    $('reslist').innerHTML = '';
  }
  applyLayout();
}

// ---------- 搜索记录（sousuo.html 搜索页；其它页无容器自动跳过）----------
function loadSearchRec() {
  var box = $('searchrec');
  if (!box) return;
  fetchJSON('/api/search/log').then(function (d) {
    if (d && d.ok) renderSearchRec(d.list || []);
  }).catch(function () {});
}

function renderSearchRec(list) {
  var box = $('searchrec');
  if (!box) return;
  box.innerHTML = '';
  if (!list.length) {
    box.innerHTML = '<span class="recnone">暂无搜索记录</span>';
    return;
  }
  var clear = document.createElement('button');
  clear.className = 'recclear';
  clear.textContent = '清空全部';
  clear.onclick = function () {
    fetch('/api/search/clear', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' })
      .then(function () { loadSearchRec(); })
      .catch(function () {});
  };
  list.forEach(function (r) {
    var d = document.createElement('span');
    d.className = 'recitem';
    d.innerHTML = esc(r.kw) + '<i class="recx" title="删除这条">×</i>';
    d.onclick = function () { $('kw').value = r.kw; doSearch(); window.scrollTo(0, 0); };
    d.querySelector('.recx').onclick = function (ev) {
      ev.stopPropagation();
      fetch('/api/search/del', { method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ id: r.id }) })
        .then(function () { loadSearchRec(); })
        .catch(function () {});
    };
    box.appendChild(d);
  });
  box.appendChild(clear);
}

async function doSearch() {
  const kw = $('kw').value.trim();
  if (!kw) { $('kw').focus(); return; }

  // 搜索词上报服务端（后台审计留存；用户删除自己的记录不影响审计）
  try {
    fetch('/api/search/log', { method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ kw: kw }) }).then(function () { loadSearchRec(); }).catch(function () {});
  } catch (e) {}

  const targets = activeSource ? sources.filter(s => s.id === activeSource) : sources;
  $('reslist').innerHTML = '';
  $('ph').style.display = 'block';
  $('ph').textContent = '正在搜索「' + kw + '」…';

  let fails = 0;
  const res = await Promise.allSettled(targets.map(async s => {
    try {
      const j = await fetchJSON(buildURL(s, 1, kw), s.headers);
      return flatten(j, s.id);
    } catch (e) {
      fails++;
      throw e;
    }
  }));

  let got = [];
  res.forEach(r => { if (r.status === 'fulfilled') got = got.concat(r.value); });

  // 去重
  const seen = new Set();
  got = got.filter(i => {
    const k = i.title + '|' + (i.year || '');
    if (seen.has(k)) return false;
    seen.add(k);
    return true;
  });

  // 有的接口会把整库都吐回来，只保留标题里真含关键词的
  const hit = got.filter(i => i.title.indexOf(kw) >= 0);
  let list = hit.length ? hit : got;
  // 「其他」组仅授权账号可见：其它账号/未登录的搜索结果一律滤掉
  list = filterQita(list);

  if (!list.length) {
    $('ph').style.display = 'block';
    $('ph').textContent = '没搜到「' + kw + '」' + (fails ? '（' + fails + ' 个源请求失败）' : '');
  } else {
    $('ph').style.display = 'none';
  }
  renderResults(list);
}

function renderResults(list) {
  const box = $('reslist');
  box.innerHTML = '';
  list.forEach(it => {
    const d = document.createElement('div');
    d.className = 'row';
    const sub = [it.year, it.cat].filter(Boolean).join(' · ');
    d.innerHTML =
      '<div class="th">' +
        (it.poster ? '<img src="' + esc(it.poster) + '" loading="lazy" onerror="this.style.display=\'none\'">' : '') +
      '</div>' +
      '<div class="meta">' +
        '<div class="t">' + esc(it.title) + '</div>' +
        '<div class="s">' + esc(sub) + (sub ? ' · ' : '') + it.eps.length + ' 集</div>' +
        (it.remark ? '<div class="r">' + esc(it.remark) + '</div>' : '') +
      '</div>';
    d.onclick = () => openPlayer(it);
    box.appendChild(d);
  });
}

// 顶部搜索按钮：直接进搜索页（网址与侧边一致）
$('sbtn').onclick = () => { location.href = '/index/sousuo.html'; };
$('srchback').onclick = () => toggleSearch(false);
// 片库左上角「返回」：站内跳过来的就真的后退一步（保留筛选状态），
// 直接打开/没有站内历史的回推荐页，避免浏览器后退退到主页去
var _snBack = $('snBack');
if (_snBack) _snBack.onclick = function () {
  var same = document.referrer && document.referrer.indexOf(location.hostname) >= 0;
  if (same && history.length > 1) { history.back(); }
  else { location.href = 'tuijian.html'; }
};
$('dlbtn').onclick = () => { location.href = '/install.html'; };
$('gobtn').onclick = () => { doSearch(); $('kw').blur(); };
$('kw').addEventListener('keydown', e => {
  if (e.key === 'Enter') { e.preventDefault(); doSearch(); $('kw').blur(); }
});

// ---------- 播放 ----------
var curLines = [], curLine = 0, lineMs = [], lineRes = [], lineKbps = [], probed = false;

// 影片详情：年份/地区/语言/类型 + 导演 + 主演 + 简介（可展开）
function renderInfo(item) {
  var box = $('pinfo');
  if (!box) return;
  box.innerHTML = '';

  var meta = [];
  var date = item.pubdate ? String(item.pubdate).slice(0, 10) : (item.year || '');
  if (date) meta.push('<span>' + esc(date) + '</span>');
  if (item.area) meta.push('<span>' + esc(item.area) + '</span>');
  if (item.cat) meta.push('<span class="t">' + esc(item.cat) + '</span>');
  if (item.lang) meta.push('<span>' + esc(item.lang) + '</span>');
  if (item.remark) meta.push('<span class="r">' + esc(item.remark) + '</span>');

  var dir = splitNames(item.director, 4);
  var act = splitNames(item.actor, 8);
  var desc = cleanHtml(item.content) || cleanHtml(item.blurb);
  var tags = splitNames(item.tags, 6);

  var html = '';
  if (meta.length) html += '<div class="pifmeta">' + meta.join('') + '</div>';
  if (tags.text) html += '<div class="piftags">' + tags.text.split(' / ').map(function (x) {
    return '<i>' + esc(x) + '</i>';
  }).join('') + '</div>';
  if (dir.text) html += '<div class="pifrow"><b>导演</b><div>' + esc(dir.text) + '</div></div>';
  if (act.text) html += '<div class="pifrow"><b>主演</b><div>' + esc(act.text) +
                        (act.more ? '<em class="pifrest"> 等 ' + (act.more + 8) + ' 人</em>' : '') + '</div></div>';
  if (desc) {
    html += '<div class="pifdesc" id="pifdesc">' + esc(desc) + '</div>' +
            '<a class="pifmore" id="pifmore">展开简介</a>';
  }

  box.innerHTML = html;
  if (!html) { box.style.display = 'none'; return; }
  box.style.display = 'block';

  // 简介超过 3 行才给「展开」，短简介不显示按钮
  var d = $('pifdesc');
  var btn = $('pifmore');
  if (d && btn) {
    setTimeout(function () {
      if (d.scrollHeight <= d.clientHeight + 20) {
        btn.style.display = 'none';
        d.classList.add('open');
      }
    }, 60);
    btn.onclick = function () {
      var open = d.classList.toggle('open');
      btn.textContent = open ? '收起' : '展开简介';
    };
  }
}

async function openPlayer(item) {
  current = item;
  curLines = (item.lines && item.lines.length) ? item.lines : [item.eps];
  curLine = 0;
  currentEp = 0;
  lineMs = [];
  lineRes = [];
  lineKbps = [];
  probed = false;
  resumeInfo = null;
  hideResumeBar();
  $('ptitle').textContent = item.title;
  renderInfo(item);
  syncFavBtn(item);
  renderLines();
  renderEps(curLines[0], 0);
  // 打开影片即落到它的专属页地址：/index/pianku/<分类>/<源-vod_id>.html
  var mu = movieUrlOf(item);
  if (mu) { try { history.replaceState(null, '', mu); } catch (e) {} }
  $('player').classList.add('on');

  // 读取这台设备上次看到哪了（按登录用户存服务端），再决定从第几集开始
  var p = await loadProgressFor(item, 800);
  if (current !== item) return;   // 等待期间用户又点了别的片，放弃这次结果
  var startEp = 0;
  if (p && p.epi >= 0 && p.epi < curLines[0].length) startEp = p.epi;
  if (p) resumeInfo = p;
  renderEps(curLines[0], startEp);
  play(startEp);
  if (p && p.pos > 3) showResumeBar(p, startEp);

  // 延后一点再测速，避免和首片预取抢服务器到 CDN 的带宽
  setTimeout(probeLines, 1500);
}

// 2160x1080 这种是横向裁切，按「高」判档；3840x1632 就是 4K
function shortRes(res) {
  if (!res) return '';
  var m = /(\d+)\s*x\s*(\d+)/i.exec(res);
  if (!m) return res;
  var h = parseInt(m[2], 10);
  if (!h) return res;
  if (h >= 2000) return '4K';
  if (h >= 1000) return '1080P';
  if (h >= 700) return '720P';
  if (h >= 500) return '480P';
  return h + 'P';
}

function qFromKbps(k) {
  if (!k) return '';
  if (k < 700) return '标清';
  if (k < 1800) return '高清';
  if (k < 3500) return '超清';
  return '蓝光';
}

function renderLines() {
  var box = $('linebox');
  var hd = $('linehd');
  box.innerHTML = '';
  if (curLines.length < 2) {
    box.style.display = 'none';
    if (hd) hd.style.display = 'none';
    return;
  }
  box.style.display = 'flex';
  if (hd) hd.style.display = 'block';

  var best = -1, bestMs = 1e9;
  lineMs.forEach(function (ms, i) { if (ms > 0 && ms < bestMs) { bestMs = ms; best = i; } });

  curLines.forEach(function (eps, i) {
    var b = document.createElement('button');
    b.className = 'linebtn' + (i === curLine ? ' on' : '');
    var label = (current && current.lineNames && current.lineNames[i]) ? current.lineNames[i] : ('线路' + (i + 1));
    var q = shortRes(lineRes[i]) || qFromKbps(lineKbps[i]);
    var txt = q ? (label + ' · ' + q) : label;
    if (lineRes[i] || lineKbps[i]) {
      b.title = label + ' · ' + (lineRes[i] || '') + (lineKbps[i] ? ' · ' + lineKbps[i] + 'kbps' : '');
    }
    var ms = lineMs[i];
    var tail = '';
    if (ms === undefined) tail = '<span class="ms">测速中</span>';
    else if (ms === 0) tail = '<span class="ms">超时</span>';
    else if (lineKbps[i] >= 2800) tail = '<span class="slow">⚠' + ms + 'ms</span>';
    else tail = (i === best ? '<span class="fast">⚡' : '<span class="ms">') + ms + 'ms</span>';
    b.innerHTML = esc(txt) + tail;
    b.onclick = function () { switchLine(i); };
    box.appendChild(b);
  });
}

function probeLines() {
  lineMs = curLines.map(function () { return undefined; });
  lineRes = curLines.map(function () { return ''; });
  lineKbps = curLines.map(function () { return 0; });
  probed = true;
  curLines.forEach(function (eps, i) {
    var first = eps && eps[0] ? eps[0].url : '';
    if (!first) { lineMs[i] = 0; renderLines(); return; }
    fetch('/speed?u=' + encodeURIComponent(first), { cache: 'no-store' })
      .then(function (r) { return r.json(); })
      .then(function (d) {
        lineMs[i] = d && d.ok ? d.ms : 0;
        lineRes[i] = (d && d.res) || '';
        lineKbps[i] = (d && d.kbps) || 0;
        renderLines();
        autoPickFastest();
      })
      .catch(function () { lineMs[i] = 0; renderLines(); });
  });
  renderLines();
}

function autoPickFastest() {
  var best = -1, bestMs = 1e9;
  lineMs.forEach(function (ms, i) { if (ms > 0 && ms < bestMs) { bestMs = ms; best = i; } });
  if (best < 0 || best === curLine) return;
  // 已经在看了就别打断，只有开播前 15 秒内才自动切
  var v = $('video');
  if (v && v.currentTime > 15) return;
  switchLine(best, true);
}

function switchLine(i, auto) {
  if (i === curLine || !curLines[i]) return;
  curLine = i;
  playErr('');
  renderLines();
  renderEps(curLines[i], currentEp);
  play(currentEp);
}



function renderEps(eps, idx) {
  const box = $('epgrid');
  box.innerHTML = '';
  // 上次播到的集数：即使这次从头看，也给它一个「上次」角标
  const lastEpi = (resumeInfo && resumeInfo.epi >= 0 && resumeInfo.epi < eps.length)
    ? resumeInfo.epi : -1;
  eps.forEach((e, i) => {
    const d = document.createElement('div');
    d.className = 'ep' + (i === idx ? ' on' : '') + (i === lastEpi ? ' was' : '');
    d.textContent = e.name;
    if (i === lastEpi) {
      const tag = document.createElement('i');
      tag.className = 'wasTag';
      tag.textContent = '上次';
      d.appendChild(tag);
    }
    d.onclick = () => { renderEps(eps, i); play(i); };
    box.appendChild(d);
  });
}

// 桌面 Chrome/Edge/Firefox 都不支持原生 HLS（只有 Safari 支持），
// 必须挂 hls.js 用 MSE 播。hls.min.js 是本地托管的，不依赖外网 CDN。
let hls = null, hlsLoading = false, hlsQueue = [];

function loadHlsLib(cb) {
  if (window.Hls) { cb(); return; }
  hlsQueue.push(cb);
  if (hlsLoading) return;
  hlsLoading = true;
  var sc = document.createElement('script');
  sc.src = '/hls.min.js';
  sc.onload = function () {
    hlsLoading = false;
    var q = hlsQueue; hlsQueue = [];
    for (var i = 0; i < q.length; i++) q[i]();
  };
  sc.onerror = function () {
    hlsLoading = false;
    hlsQueue = [];
    playErr('播放内核加载失败，刷新一下页面再试');
  };
  document.head.appendChild(sc);
}

function stopHls() {
  if (hls) { try { hls.destroy(); } catch (e) {} hls = null; }
}

function playErr(msg) {
  var el = $('perr');
  if (!msg) { el.className = 'perr'; el.textContent = ''; return; }
  el.textContent = msg;
  el.className = 'perr on';
}

function playUrl(url) {
  var v = $('video');
  playToken++;
  stopHls();
  playErr('');
  try { v.pause(); } catch (e) {}
  v.removeAttribute('src');
  try { v.load(); } catch (e) {}

  var isM3u8 = /\.m3u8(\?|#|$)/i.test(url);
  var isMp4 = /\.(mp4|m4v)(\?|#|$)/i.test(url);
  // 有些源给的根本不是播放地址，而是 /play/xxxx 这种分享页（虎牙/红牛/非凡），
  // 真链藏在页面里。这种也交给服务端：/hls 会先解析页面再吐清单。
  var isHls = isM3u8 || (!isMp4 && USE_SERVER_PROXY);

  // 这些源的分片是「JPEG 外壳 + 真 TS」或 AES-128 加密，
  // 浏览器直接拉会当成图片或乱码，所以统一走服务端代理：
  // /hls 改写清单，/seg 剥壳 / 透传，key 也一起转发。
  var playSrc = (isHls || !isMp4) ? ('/hls?url=' + encodeURIComponent(url)) : url;

  if (!isHls) {
    v.src = playSrc;
    v.play().catch(function () {});
    return;
  }

  // Chromium 的 canPlayType 对 apple.mpegurl 有时会返回 "maybe"，
  // 拿它当判据会把 Edge/Chrome 误判成"原生支持"，结果塞个 m3u8 给 video 就黑屏。
  // 只认 Safari。
  var isSafari = /^((?!chrome|android|crios|fxios|edg|opr).)*safari/i.test(navigator.userAgent);
  var nativeOk = isSafari && !!v.canPlayType('application/vnd.apple.mpegurl');

  if (nativeOk) {
    // iOS / macOS Safari：原生播放器直接吃 m3u8，不需要 hls.js。
    // 本地版（LOCAL）一律先走 /hls 真代理：清单和分片都由 App 带上 UA + Referer 去拉，
    // AVPlayer 自己直连 CDN 不带这些头，虎牙这类源会直接拒，表现就是一直黑屏转圈。
    var isIOS2 = /iPad|iPhone|iPod/.test(navigator.userAgent) ||
                 (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
    var nativeTry = (isIOS2 && isM3u8 && !LOCAL) ? url : playSrc;
    v.src = nativeTry;
    v.play().catch(function () {});
    var tk = playToken;
    var isIOS = /iPad|iPhone|iPod/.test(navigator.userAgent) ||
                (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
    if (!isIOS) {
      setTimeout(function () {
        if (tk !== playToken) return;
        if (!v.currentTime && v.readyState < 2) startHlsProxy(url);
      }, 3500);
    } else {
      // iOS 上 hls.js 用不了（依赖 MSE），只能在「代理」和「直连」之间换一次
      setTimeout(function () {
        if (tk !== playToken) return;
        if (!v.currentTime && v.readyState < 2) {
          var alt = (nativeTry === url) ? playSrc : url;
          if (alt !== nativeTry) {
            v.src = alt;
            v.play().catch(function () {});
          }
          var tk2 = playToken;
          setTimeout(function () {
            if (tk2 !== playToken) return;
            if (!v.currentTime && v.readyState < 2) {
              playErr('这条线路加载慢，换成「线路2」试试');
            }
          }, 15000);
        }
      }, 8000);
    }
  } else if (USE_SERVER_PROXY) {
    // 桌面走服务端的剥壳代理：tsb3.bdzybf22.com 是海外节点，
    // 国内直连又慢又不稳，服务器（广州）回源反而更稳
    startHlsProxy(url);
  } else {
    // 备用：前端剥壳直连 CDN（流量走用户带宽），改了开关才走这条
    startHlsDirect(url);
  }
}

var playToken = 0;

// 是否让服务器代拉视频。true = 走 /hls 服务端剥壳；false = 前端剥壳直连 CDN
var USE_SERVER_PROXY = true;

var StripLoaderClass = null;

// 找 TS 起点：前若干字节是 JPEG 头，后面是 188 字节一包的 TS
function findTsStart(u8) {
  var n = Math.min(u8.length, 8192);
  for (var i = 0; i < n; i++) {
    if (u8[i] !== 0x47) continue;
    if (i + 564 < u8.length && u8[i + 188] === 0x47 &&
        u8[i + 376] === 0x47 && u8[i + 564] === 0x47) {
      return i;
    }
  }
  return 0;
}

// 自定义 hls.js loader：分片直连 CDN，拿回 ArrayBuffer 后当场剥壳再交给 MSE。
// 好处是视频流量走用户自己的带宽，服务器只发一个几十 KB 的页面。
function makeStripLoaderClass(Hls) {
  if (StripLoaderClass) return StripLoaderClass;

  function StripLoader(config) {
    this.config = config || {};
    this.ctrl = null;
    this.dead = false;
  }
  StripLoader.prototype.destroy = function () { this.abort(); };
  // hls.js 偶尔会问这两个可选方法，给个空实现免得它拿到 undefined
  StripLoader.prototype.getResponseHeader = function () { return null; };
  StripLoader.prototype.getCacheAge = function () { return null; };
  StripLoader.prototype.abort = function () {
    this.dead = true;
    if (this.ctrl) { try { this.ctrl.abort(); } catch (e) {} }
  };
  StripLoader.prototype.load = function (context, config, callbacks) {
    var self = this;
    var url = context.url;
    var wantBuf = context.responseType === 'arraybuffer';
    var t0 = Date.now();
    var stats = { aborted: false, loaded: 0, retry: 0, total: 0,
                  trequest: t0, tfirst: t0, tload: t0 };

    this.dead = false;
    if (typeof AbortController !== 'undefined') {
      this.ctrl = new AbortController();
    }
    var opt = { cache: 'no-store', credentials: 'omit' };
    if (this.ctrl) opt.signal = this.ctrl.signal;

    fetch(url, opt).then(function (r) {
      if (!r.ok) throw new Error('HTTP ' + r.status);
      stats.tfirst = Date.now();
      return wantBuf ? r.arrayBuffer() : r.text();
    }).then(function (data) {
      if (self.dead) return;
      stats.tload = Date.now();
      if (wantBuf) {
        var u8 = new Uint8Array(data);
        if (u8.length > 4 && u8[0] === 0xFF && u8[1] === 0xD8) {
          var off = findTsStart(u8);
          if (off > 0) data = data.slice(off);
        }
        stats.loaded = data.byteLength;
        stats.total = data.byteLength;
      }
      callbacks.onSuccess({ url: url, data: data }, stats, context, null);
    }).catch(function (err) {
      if (self.dead) return;
      callbacks.onError({ code: 0, text: (err && err.message) || 'network' },
                        context, null, stats);
    });
  };

  StripLoaderClass = StripLoader;
  return StripLoader;
}

// 桌面：直连 CDN + 前端剥壳
function startHlsDirect(url) {
  var v = $('video');
  stopHls();
  loadHlsLib(function () {
    if (!(window.Hls && Hls.isSupported())) { startHlsProxy(url); return; }

    var Loader = makeStripLoaderClass(Hls);
    try {
      hls = new Hls({ loader: Loader, enableWorker: true,
                      maxBufferLength: 30, backBufferLength: 30 });
    } catch (e) { startHlsProxy(url); return; }

    var fellBack = false;
    hls.on(Hls.Events.ERROR, function (evt, data) {
      if (!data || !data.fatal) return;
      // CDN 不给跨域头就走不通，这时退回服务端代理
      if (data.type === Hls.ErrorTypes.NETWORK_ERROR && !fellBack) {
        fellBack = true;
        startHlsProxy(url);
        return;
      }
      playErr('这条线路播不了（分片被拦或格式不支持），换一集试试');
    });
    hls.loadSource(url);
    hls.attachMedia(v);
    v.play().catch(function () {});
  });
}

// Safari 原生 / 兜底：走服务端 /hls 剥壳
function startHlsProxy(url) {
  var v = $('video');
  stopHls();
  var src = '/hls?url=' + encodeURIComponent(url);
  loadHlsLib(function () {
    if (!(window.Hls && Hls.isSupported())) {
      v.src = src;
      v.play().catch(function () {});
      return;
    }
    try {
      hls = new Hls({ enableWorker: true, maxBufferLength: 30, backBufferLength: 30 });
    } catch (e) {
      v.src = src;
      v.play().catch(function () {});
      return;
    }
    hls.on(Hls.Events.ERROR, function (evt, data) {
      if (!data || !data.fatal) return;
      if (data.type === Hls.ErrorTypes.NETWORK_ERROR) {
        try { hls.startLoad(); return; } catch (e) {}
      }
      playErr('这条线路播不了（分片被拦或格式不支持），换一集试试');
    });
    hls.loadSource(src);
    hls.attachMedia(v);
    v.play().catch(function () {});
  });
}

function play(i) {
  if (!curLines[curLine] || !curLines[curLine][i]) return;
  saveProgressNow();          // 切集前先落盘上一集的进度
  currentEp = i;
  playUrl(curLines[curLine][i].url);
  if (typeof reportHistory === 'function') reportHistory();
}

$('close').onclick = () => {
  saveProgressNow(true);
  hideResumeBar();
  var inf = $('pinfo');
  if (inf) { inf.innerHTML = ''; inf.style.display = 'none'; }
  stopHls();
  $('video').pause(); $('video').removeAttribute('src'); $('video').load();
  playErr('');
  $('player').classList.remove('on');
  // 从影片专属页地址回到列表页地址
  if (PAGE_MODE === 'lib') syncUrl();
};

// ---------- 投屏 ----------
// 三条路，按浏览器能力择优：
//   1. Remote Playback API（Chrome/Edge 的 Cast、部分安卓浏览器）
//   2. WebKit 的 AirPlay 选择器（iOS Safari / macOS）
//   3. 服务端 DLNA（只在本机跑、且电视同网段时可用）
function currentMediaURL() {
  if (!curLines[curLine] || !curLines[curLine][currentEp]) return '';
  return curLines[curLine][currentEp].url;
}

async function castFlow() {
  const v = $('video');
  if (v.remote && typeof v.remote.prompt === 'function') {
    try { await v.remote.prompt(); return; } catch (e) { /* 用户取消 */ }
  }
  if (typeof v.webkitShowPlaybackTargetPicker === 'function') {
    v.webkitShowPlaybackTargetPicker();
    return;
  }
  openCastSheet();
}

async function openCastSheet() {
  $('castsheet').classList.add('on');
  $('castlist').innerHTML = '';
  $('casttip').textContent = '正在搜索局域网里的电视…';
  try {
    const r = await fetch('/dlna/devices', { cache: 'no-store' });
    const d = await r.json();
    const devs = d.devices || [];
    if (!devs.length) {
      $('casttip').innerHTML =
        '没发现可投的设备。<br>' +
        'DLNA 只能扫到和<b>服务器同一局域网</b>的电视。当前服务器在云端，' +
        '扫不到你家里的设备 —— 这是网络决定的，不是坏了。<br><br>' +
        'iPhone 用 AirPlay：点播放器右上角的投屏图标，或在控制中心点「屏幕镜像」。';
      return;
    }
    $('casttip').textContent = '点选设备开始播放';
    devs.forEach(dv => {
      const el = document.createElement('div');
      el.className = 'dev';
      el.innerHTML = '<div><div class="nm">' + esc(dv.name) + '</div>' +
        (dv.model ? '<div class="md">' + esc(dv.model) + '</div>' : '') + '</div>';
      el.onclick = () => doCast(dv.control);
      $('castlist').appendChild(el);
    });
  } catch (e) {
    $('casttip').textContent = '搜索失败：' + e.message;
  }
}

async function doCast(control) {
  const media = currentMediaURL();
  if (!media) { $('casttip').textContent = '没有可投的播放地址'; return; }
  $('casttip').textContent = '正在推送到设备…';
  const body = 'control=' + encodeURIComponent(control) + '&url=' + encodeURIComponent(media);
  try {
    const r = await fetch('/dlna/cast', {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: body
    });
    const d = await r.json();
    if (d.ok) {
      $('castsheet').classList.remove('on');
      $('video').pause();
    } else {
      $('casttip').textContent = '推送失败：' + (d.error || '设备拒绝了（很多电视不认 m3u8/HLS）');
    }
  } catch (e) {
    $('casttip').textContent = '推送失败：' + e.message;
  }
}

$('castbtn').onclick = castFlow;
$('castclose').onclick = () => $('castsheet').classList.remove('on');
$('castsheet').onclick = (e) => { if (e.target === $('castsheet')) $('castsheet').classList.remove('on'); };

// ---------- 账号（只用来记播放历史） ----------
var me = null;

function loadMe() {
  fetch('/api/me', { cache: 'no-store' })
    .then(function (r) { return r.json(); })
    .then(function (d) { me = d.user || null; })
    .catch(function () { me = null; });
}

// 播放时上报，同一部片一天只留一条，服务端会更新集数
var lastReport = 0;
function reportHistory() {
  if (!me) return;
  var now = Date.now();
  if (now - lastReport < 4000) return;
  lastReport = now;
  var eps = curLines[curLine];
  var e = eps && eps[currentEp];
  if (!e || !current) return;
  fetch('/api/history', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      title: current.title,
      src: (current.src || ''),
      ep: e.name,
      epi: currentEp,
      url: e.url,
      cover: current.poster || ''
    })
  }).catch(function () {});
}

// ---------- 观看进度（下次打开自动跳到上次集数/时间） ----------
// 影片的唯一键：源 + 片名（和 movieUrlOf 的编号同思路，跨线路稳定）
var resumeInfo = null;          // 本次打开时读到的上次进度
var progKey = '';               // 当前影片的进度键
var progTick = 0;               // 上次写库时间，节流用
var PROG_MIN_GAP = 5000;        // 播放中最多 5 秒写一次
function videoKeyOf(item) {
  if (!item) return '';
  return ((item.src || '') + '|' + (item.title || '')).slice(0, 300);
}

function loadProgressFor(item, timeoutMs) {
  var key = videoKeyOf(item);
  progKey = key;
  return new Promise(function (resolve) {
    if (!key) { resolve(null); return; }   // 未登录时服务端返回 null，前端不必等 me 加载完
    var done = false;
    var t = setTimeout(function () { if (!done) { done = true; resolve(null); } }, timeoutMs || 800);
    fetch('/api/progress?key=' + encodeURIComponent(key), { cache: 'no-store' })
      .then(function (r) { return r.json(); })
      .then(function (d) {
        if (done) return;
        done = true; clearTimeout(t);
        resolve(d && d.ok ? d.p : null);
      })
      .catch(function () { if (!done) { done = true; clearTimeout(t); resolve(null); } });
  });
}

function saveProgressNow(force) {
  var v = $('video');
  if (!current || !progKey) return;   // 未登录服务端会忽略写入
  if (!v || !isFinite(v.duration) || v.duration <= 0) return;
  var pos = v.currentTime || 0;
  if (pos < 3) return;                       // 刚起播的几秒不算看过
  if (pos > v.duration - 5) pos = 0;         // 已经看完 → 归零，下次从头
  var now = Date.now();
  if (!force && now - progTick < PROG_MIN_GAP) return;
  progTick = now;
  var eps = curLines[curLine] || [];
  var e = eps[currentEp] || {};
  var body = {
    key: progKey, title: current.title, src: (current.src || ''),
    cover: (current.poster || ''), epi: currentEp, epname: (e.name || ''),
    pos: pos, dur: v.duration
  };
  fetch('/api/progress', {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body), keepalive: true
  }).catch(function () {});
}

// 播放中定时写进度；页面关闭/切后台也落一次
(function bindProgressSavers() {
  var v = $('video');
  if (!v) return;
  v.addEventListener('timeupdate', function () { saveProgressNow(false); });
  window.addEventListener('pagehide', function () { saveProgressNow(true); });
  document.addEventListener('visibilitychange', function () {
    if (document.visibilityState === 'hidden') saveProgressNow(true);
  });
})();

function fmtClock(sec) {
  sec = Math.max(0, Math.floor(sec || 0));
  var h = Math.floor(sec / 3600), m = Math.floor((sec % 3600) / 60), s = sec % 60;
  function z(n) { return (n < 10 ? '0' : '') + n; }
  return h > 0 ? (h + ':' + z(m) + ':' + z(s)) : (z(m) + ':' + z(s));
}

function hideResumeBar() {
  var el = $('resumebar');
  if (el) el.style.display = 'none';
}

function showResumeBar(p, startEp) {
  var el = $('resumebar');
  if (!el) {
    el = document.createElement('div');
    el.id = 'resumebar';
    el.className = 'resumebar';
    $('player').insertBefore(el, $('perr'));
  }
  var epName = p.epname || ((curLines[curLine] && curLines[curLine][startEp] &&
               curLines[curLine][startEp].name) || ('第' + (startEp + 1) + '集'));
  var when = '';
  if (p.ts) {
    var d = new Date(p.ts * 1000);
    function z(n) { return (n < 10 ? '0' : '') + n; }
    when = d.getFullYear() + '-' + z(d.getMonth() + 1) + '-' + z(d.getDate()) +
           ' ' + z(d.getHours()) + ':' + z(d.getMinutes());
  }
  el.innerHTML =
    '<div class="rbText">上次看到 <b>' + esc(epName) + '</b> · ' +
      fmtClock(p.pos) + (p.dur > 0 ? ' / ' + fmtClock(p.dur) : '') +
      (when ? '<span class="rbWhen">' + when + '</span>' : '') +
    '</div>' +
    '<div class="rbBtns">' +
      '<button id="rbGo">继续上次 ' + fmtClock(p.pos) + '</button>' +
      '<button id="rbNew">从头播放</button>' +
      '<button id="rbClose" aria-label="关闭">×</button>' +
    '</div>';
  el.style.display = 'flex';
  $('rbGo').onclick = function () {
    var v = $('video');
    var target = Math.min(p.pos, (isFinite(v.duration) ? v.duration : p.pos) - 0.5);
    try { v.currentTime = Math.max(0, target); } catch (e) {}
    hideResumeBar();
  };
  $('rbNew').onclick = function () {
    try { $('video').currentTime = 0; } catch (e) {}
    hideResumeBar();
  };
  $('rbClose').onclick = hideResumeBar;
}

// ---------- 轻提示 ----------
function toast(msg) {
  var t = document.getElementById('toast');
  if (!t) {
    t = document.createElement('div');
    t.id = 'toast';
    t.className = 'toast';
    document.body.appendChild(t);
  }
  t.textContent = msg;
  t.classList.add('on');
  clearTimeout(t._tm);
  t._tm = setTimeout(function () { t.classList.remove('on'); }, 2400);
}

// ---------- 显示设置（播放设备 / 分辨率） ----------
// 「设备」决定版心宽度和卡片最小宽度，本质是给同一个页面套不同的布局密度。
var DISPLAY = {
  dev: 'pc',        // phone | pad | pc
  res: '4k'         // 1080 | 2k | 4k
};

var PRESETS = {
  phone: { max: '430px',  card: '122px', seg: false },
  pad:   { max: '900px',  card: '150px', seg: false },
  '1080':{ max: '1440px', card: '170px', seg: true },
  '2k':  { max: '1760px', card: '184px', seg: true },
  '4k':  { max: '100%',   card: '196px', seg: true }
};

var RES_LABEL = { '1080': '1080P', '2k': '2K', '4k': '4K（铺满）' };

function applyDisplay() {
  var p = (DISPLAY.dev === 'pc') ? PRESETS[DISPLAY.res] : PRESETS[DISPLAY.dev];
  if (!p) p = PRESETS['4k'];
  var root = document.documentElement;
  root.setAttribute('data-dev', DISPLAY.dev);

  // 真机本来就是手机/平板宽度，不需要再套一层 430/900 的窄栏。
  // 只有在大屏上「预览」这两个档位时才限宽。
  var max = p.max;
  var vw = window.innerWidth || 0;
  if (DISPLAY.dev === 'phone' && vw < 760) max = '100%';
  if (DISPLAY.dev === 'pad' && vw < 1000) max = '100%';

  root.style.setProperty('--content-max', max);
  root.style.setProperty('--card-min', p.card);
  try {
    localStorage.setItem('fp_display', JSON.stringify(DISPLAY));
  } catch (e) {}
  renderSetUI();
}

function renderSetUI() {
  var devBox = $('setDev');
  var resBox = $('setRes');
  if (!devBox) return;
  for (var i = 0; i < devBox.children.length; i++) {
    var b = devBox.children[i];
    b.className = (b.getAttribute('data-dev') === DISPLAY.dev) ? 'on' : '';
  }
  if (resBox) {
    for (var j = 0; j < resBox.children.length; j++) {
      var r = resBox.children[j];
      r.className = (r.getAttribute('data-res') === DISPLAY.res) ? 'on' : '';
    }
  }
  var wrap = $('setResWrap');
  if (wrap) wrap.style.display = (DISPLAY.dev === 'pc') ? 'block' : 'none';

  var tip = $('setTip');
  if (tip) {
    if (DISPLAY.dev === 'phone') {
      tip.textContent = '按手机宽度（430px）预览，卡片会排成 3 列。';
    } else if (DISPLAY.dev === 'pad') {
      tip.textContent = '按 iPad 宽度（900px）预览，适合横屏看。';
    } else {
      tip.textContent = '当前 ' + (RES_LABEL[DISPLAY.res] || '') +
        '：内容宽度跟着档位走，4K 是铺满整个窗口。';
    }
  }
}

function loadDisplay() {
  try {
    var raw = localStorage.getItem('fp_display');
    if (raw) {
      var d = JSON.parse(raw);
      if (d && d.dev) DISPLAY.dev = d.dev;
      if (d && d.res) DISPLAY.res = d.res;
    }
  } catch (e) {}
  // 首次进来：手机/平板自动用对应档位，电脑默认 4K 铺满
  var w = window.innerWidth || 1024;
  if (!localStorage.getItem('fp_display')) {
    if (w < 700) DISPLAY.dev = 'phone';
    else if (w < 1000) DISPLAY.dev = 'pad';
    else { DISPLAY.dev = 'pc'; DISPLAY.res = '4k'; }
  }
  // 大屏上不套手机/平板窄栏：这两个档位是给真机用的预览档。
  // 之前在小窗口或手机上打开过会把偏好写死到 localStorage，
  // 电脑再打开就一直是一条 430/900px 窄列，还会把左侧栏藏掉。
  // 这里把大屏强制回落到 pc；用户仍可在设置里临时预览，刷新后回桌面。
  if (w >= 1000 && (DISPLAY.dev === 'phone' || DISPLAY.dev === 'pad')) {
    DISPLAY.dev = 'pc';
    if (!DISPLAY.res) DISPLAY.res = '4k';
  }
  applyDisplay();
}

function openSet(on) {
  var sh = $('setSheet');
  if (!sh) return;
  sh.classList.toggle('on', on);
  if (on) renderSetUI();
}

function bindSet() {
  if (!$('gear')) return;
  $('gear').onclick = function () { openSet(true); };
  var c = $('setClose');
  if (c) c.onclick = function () { openSet(false); };
  var sh = $('setSheet');
  if (sh) sh.onclick = function (e) { if (e.target === sh) openSet(false); };

  var devBox = $('setDev');
  if (devBox) {
    devBox.onclick = function (e) {
      var b = e.target.closest ? e.target.closest('button') : null;
      if (!b) return;
      DISPLAY.dev = b.getAttribute('data-dev');
      applyDisplay();
    };
  }
  var resBox = $('setRes');
  if (resBox) {
    resBox.onclick = function (e) {
      var b = e.target.closest ? e.target.closest('button') : null;
      if (!b) return;
      DISPLAY.res = b.getAttribute('data-res');
      applyDisplay();
    };
  }
  document.addEventListener('keydown', function (e) {
    if (e.key === 'Escape') openSet(false);
  });

  var rt = null;
  window.addEventListener('resize', function () {
    if (rt) clearTimeout(rt);
    rt = setTimeout(function () { applyDisplay(); }, 200);
  });
}

// 桌面上鼠标滚轮直接横滑榜单（触屏不受影响）
document.addEventListener('wheel', function (e) {
  if (Math.abs(e.deltaX) > Math.abs(e.deltaY)) return;
  var el = e.target;
  while (el && el !== document.body) {
    if (el.className && String(el.className).indexOf('shelfrow') >= 0) {
      if (el.scrollWidth > el.clientWidth) {
        el.scrollLeft += e.deltaY;
        e.preventDefault();
      }
      return;
    }
    el = el.parentNode;
  }
}, { passive: false });

// ---------- 收藏 / 追剧 ----------
// 播放器右上角加一个星标按钮：点亮=已收藏，再点取消。
// key 与观看进度同一套规则（源|片名），收藏记录里同时存影片专属页地址，用户页可直接点回去。
var favKey = '', favOn = false, favBusy = false;

function ensureFavBtn() {
  var head = document.querySelector('#player .phead');
  if (!head) return null;
  var b = document.getElementById('favbtn');
  if (b) return b;
  b = document.createElement('button');
  b.id = 'favbtn';
  b.className = 'favbtn';
  b.type = 'button';
  b.setAttribute('aria-label', '收藏');
  b.innerHTML =
    '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9"' +
    ' stroke-linecap="round" stroke-linejoin="round">' +
    '<path d="M12 3.6l2.6 5.5 6 .8-4.4 4.2 1.1 5.9L12 17.1 6.7 20l1.1-5.9L3.4 9.9l6-.8z"></path>' +
    '</svg>';
  b.onclick = function (e) { e.stopPropagation(); toggleFav(); };
  var cast = document.getElementById('castbtn');
  if (cast && cast.parentNode === head) head.insertBefore(b, cast);
  else head.appendChild(b);
  return b;
}

function paintFav() {
  var b = ensureFavBtn();
  if (!b) return;
  if (favOn) b.classList.add('on'); else b.classList.remove('on');
  b.style.display = current ? '' : 'none';
}

function syncFavBtn(item) {
  favKey = videoKeyOf(item);
  favOn = false;
  paintFav();
  if (!favKey) return;
  var k = favKey;
  fetch('/api/fav?key=' + encodeURIComponent(k), { cache: 'no-store' })
    .then(function (r) { return r.json(); })
    .then(function (d) {
      if (favKey !== k) return;              // 期间换了片，丢弃这次结果
      favOn = !!(d && d.ok && d.fav);
      paintFav();
    })
    .catch(function () {});
}

function toggleFav() {
  if (!current || !favKey || favBusy) return;
  favBusy = true;
  var body = {
    key: favKey,
    title: current.title || '',
    src: current.src || '',
    cover: current.poster || '',
    remark: current.remark || '',
    url: movieUrlOf(current) || '',
    act: 'toggle'
  };
  fetch('/api/fav', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body)
  }).then(function (r) { return r.json(); })
    .then(function (d) {
      favBusy = false;
      if (!d || !d.ok) { toast('收藏失败，稍后再试'); return; }
      favOn = !!d.fav;
      paintFav();
      toast(favOn ? '已加入追剧清单' : '已取消收藏');
    })
    .catch(function () { favBusy = false; toast('收藏失败，稍后再试'); });
}
