/* 小宇影视 · 本机会话桥（iOS 本地版专用）
 *
 * 背景：App 里的页面跑在 http://127.0.0.1:<随机端口>，WKWebView 不保证收下
 * 这个地址的 Set-Cookie，所以登录成功后下一次 /api/me 会变成未登录。
 *
 * 这里换成令牌通道：
 *   · /api/* 请求自动加 X-Fp-Token 头
 *   · 响应头里带回的新令牌【同步】存入内存 + localStorage，
 *     保证紧接着的 /api/me 一定能带上（不会像读 body 那样晚一步）
 *
 * 只用 ES5，兼容 iOS 12。
 */
(function () {
  if (window.apiFetch) { return; }

  var KEY = 'fp_token';
  var MEM = '';
  try { MEM = localStorage.getItem(KEY) || ''; } catch (e) { MEM = ''; }

  function getTok() { return MEM; }

  function setTok(t) {
    MEM = t || '';
    try {
      if (MEM) { localStorage.setItem(KEY, MEM); }
      else { localStorage.removeItem(KEY); }
    } catch (e) {}
  }

  function withTimeout(p, ms) {
    return new Promise(function (res, rej) {
      var done = false;
      var timer = setTimeout(function () {
        if (!done) { done = true; rej(new Error('timeout')); }
      }, ms);
      p.then(function (v) {
        if (!done) { done = true; clearTimeout(timer); res(v); }
      }, function (e) {
        if (!done) { done = true; clearTimeout(timer); rej(e); }
      });
    });
  }

  window.fpToken = getTok;
  window.fpSetToken = setTok;

  window.apiFetch = function (url, opt) {
    opt = opt || {};
    var h = null;
    try { h = new Headers(opt.headers || {}); } catch (e) { h = null; }
    var t = getTok();
    if (h && t && !h.has('X-Fp-Token')) { h.set('X-Fp-Token', t); }
    if (h) { opt.headers = h; }

    var p;
    try { p = fetch(url, opt); }
    catch (e) { return Promise.reject(e); }

    return withTimeout(p, 15000).then(function (res) {
      try {
        var nt = res.headers.get('X-Fp-Token');
        if (nt) { setTok(nt); }
        if (String(url).indexOf('/api/logout') >= 0) { setTok(''); }
      } catch (e) {}
      return res;
    });
  };

  // 首屏同步一次：cookie 还有效就把令牌搬到内存里
  setTimeout(function () {
    var h = {};
    if (getTok()) { h['X-Fp-Token'] = getTok(); }
    fetch('/api/me', { cache: 'no-store', headers: h })
      .then(function (r) { return r.json(); })
      .then(function (d) {
        if (d && typeof d.token === 'string' && d.token) { setTok(d.token); }
      })
      .catch(function () {});
  }, 250);
})();
