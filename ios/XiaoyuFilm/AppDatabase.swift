import Foundation
import SQLite3
import CommonCrypto

/// 本地数据库：账号、会话、播放历史、播放进度、追剧清单
/// 表结构与服务端 serve.py 保持一致，页面代码不用改就能直接用。
final class AppDatabase {

    static let shared = AppDatabase()

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "xiaoyu.db")
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init() {
        open()
        migrate()
    }

    // MARK: - 基础

    private func open() {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        else { return }
        let path = dir.appendingPathComponent("xiaoyu.db").path
        if sqlite3_open(path, &db) != SQLITE_OK {
            db = nil
        }
        sqlite3_busy_timeout(db, 3000)
    }

    private func migrate() {
        let sql = """
        CREATE TABLE IF NOT EXISTS users(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT UNIQUE NOT NULL,
            salt TEXT NOT NULL,
            hash TEXT NOT NULL,
            email TEXT DEFAULT '',
            avatar TEXT DEFAULT '',
            created INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS sessions(
            token TEXT PRIMARY KEY,
            uid INTEGER NOT NULL,
            exp INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS history(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            uid INTEGER NOT NULL,
            title TEXT NOT NULL,
            src TEXT DEFAULT '',
            ep TEXT DEFAULT '',
            epi INTEGER DEFAULT 0,
            epurl TEXT DEFAULT '',
            cover TEXT DEFAULT '',
            ts INTEGER NOT NULL,
            day TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS progress(
            uid INTEGER NOT NULL,
            vkey TEXT NOT NULL,
            title TEXT DEFAULT '',
            src TEXT DEFAULT '',
            cover TEXT DEFAULT '',
            epi INTEGER DEFAULT 0,
            epname TEXT DEFAULT '',
            pos REAL DEFAULT 0,
            dur REAL DEFAULT 0,
            ts INTEGER NOT NULL,
            PRIMARY KEY(uid, vkey)
        );
        CREATE TABLE IF NOT EXISTS favs(
            uid INTEGER NOT NULL,
            vkey TEXT NOT NULL,
            title TEXT DEFAULT '',
            src TEXT DEFAULT '',
            cover TEXT DEFAULT '',
            remark TEXT DEFAULT '',
            url TEXT DEFAULT '',
            ts INTEGER NOT NULL,
            PRIMARY KEY(uid, vkey)
        );
        CREATE TABLE IF NOT EXISTS kv(
            k TEXT PRIMARY KEY,
            v TEXT DEFAULT ''
        );
        CREATE TABLE IF NOT EXISTS searches(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            uid INTEGER NOT NULL,
            kw TEXT NOT NULL,
            ts INTEGER NOT NULL
        );
        """
        exec(sql, [])
    }

    // MARK: - SQL 小工具

    @discardableResult
    func exec(_ sql: String, _ args: [Any?]) -> Bool {
        guard let db = db else { return false }

        // 不带参数 = 建表脚本，可能含多条语句。
        // 注意：sqlite3_prepare_v2 只编译第一条，"CREATE users; CREATE sessions; ..."
        // 里后面的表会被整段丢掉 —— 之前 sessions / history / progress / favs / kv
        // 全都建不出来，于是登录成功却存不住会话，/api/me 永远是未登录。
        // 这里改用 sqlite3_exec，逐条执行。
        if args.isEmpty {
            var errMsg: UnsafeMutablePointer<Int8>? = nil
            let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
            if rc != SQLITE_OK {
                if let e = errMsg { sqlite3_free(e) }
                return false
            }
            return true
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, args)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    func rows(_ sql: String, _ args: [Any?]) -> [[String: Any]] {
        guard let db = db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, args)

        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String: Any] = [:]
            let n = sqlite3_column_count(stmt)
            for i in 0..<n {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER:
                    row[name] = Int(sqlite3_column_int64(stmt, i))
                case SQLITE_FLOAT:
                    row[name] = sqlite3_column_double(stmt, i)
                case SQLITE_NULL:
                    row[name] = NSNull()
                default:
                    if let c = sqlite3_column_text(stmt, i) {
                        row[name] = String(cString: c)
                    } else {
                        row[name] = ""
                    }
                }
            }
            out.append(row)
        }
        return out
    }

    private func bind(_ stmt: OpaquePointer?, _ args: [Any?]) {
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case let v as Int:
                sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Double:
                sqlite3_bind_double(stmt, idx, v)
            case let v as String:
                sqlite3_bind_text(stmt, idx, v, -1, transient)
            case .none, is NSNull:
                sqlite3_bind_null(stmt, idx)
            default:
                sqlite3_bind_text(stmt, idx, String(describing: a!), -1, transient)
            }
        }
    }

    // MARK: - 密码

    private func randHex(_ bytes: Int) -> String {
        var buf = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &buf)
        return buf.map { String(format: "%02x", $0) }.joined()
    }

    func hashPassword(_ pw: String, saltHex: String) -> String {
        let pwBytes = Array(pw.utf8)
        var salt = [UInt8]()
        var i = saltHex.startIndex
        while i < saltHex.endIndex {
            let j = saltHex.index(i, offsetBy: 2, limitedBy: saltHex.endIndex) ?? saltHex.endIndex
            if let b = UInt8(saltHex[i..<j], radix: 16) { salt.append(b) }
            i = j
        }
        var out = [UInt8](repeating: 0, count: 32)
        pwBytes.withUnsafeBufferPointer { p in
            salt.withUnsafeBufferPointer { s in
                _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         p.baseAddress!.withMemoryRebound(to: Int8.self,
                                                                          capacity: pwBytes.count) { $0 },
                                         pwBytes.count,
                                         s.baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                         120000, &out, out.count)
            }
        }
        return out.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 键值（记住最近登录的账号）

    func setKV(_ k: String, _ v: String) {
        exec("""
             INSERT INTO kv(k,v) VALUES(?,?)
             ON CONFLICT(k) DO UPDATE SET v=excluded.v
             """, [k, v])
    }

    func getKV(_ k: String) -> String? {
        let r = rows("SELECT v FROM kv WHERE k=?", [k])
        return r.first?["v"] as? String
    }

    // MARK: - 用户

    func register(name: String, pass: String) -> (Int?, String?) {
        let salt = randHex(16)
        let h = hashPassword(pass, saltHex: salt)
        let ok = exec("INSERT INTO users(name,salt,hash,created) VALUES(?,?,?,?)",
                      [name, salt, h, Int(Date().timeIntervalSince1970)])
        if !ok { return (nil, "这个用户名已经被注册") }
        let rows = self.rows("SELECT id FROM users WHERE name=?", [name])
        guard let id = rows.first?["id"] as? Int else { return (nil, "注册失败") }
        return (id, nil)
    }

    func login(name: String, pass: String) -> (Int?, String?) {
        let rows = self.rows("SELECT id,salt,hash FROM users WHERE name=?", [name])
        guard let r = rows.first,
              let uid = r["id"] as? Int,
              let salt = r["salt"] as? String,
              let hash = r["hash"] as? String else {
            return (nil, "用户不存在")
        }
        if hashPassword(pass, saltHex: salt) != hash { return (nil, "密码不对") }
        return (uid, nil)
    }

    func user(_ uid: Int) -> [String: Any]? {
        let rows = self.rows("SELECT id,name,email,avatar,created FROM users WHERE id=?", [uid])
        guard let r = rows.first else { return nil }
        return [
            "id": r["id"] ?? 0,
            "name": r["name"] ?? "",
            "email": r["email"] ?? "",
            "avatar": r["avatar"] ?? "",
            "created": r["created"] ?? 0,
            "isAdmin": false,
        ]
    }

    func updateProfile(uid: Int, name: String?, email: String?, avatar: String?) -> Bool {
        if let n = name, !n.isEmpty {
            let taken = rows("SELECT id FROM users WHERE name=? AND id<>?", [n, uid])
            if !taken.isEmpty { return false }
            exec("UPDATE users SET name=? WHERE id=?", [n, uid])
        }
        if let e = email { exec("UPDATE users SET email=? WHERE id=?", [e, uid]) }
        if let a = avatar { exec("UPDATE users SET avatar=? WHERE id=?", [a, uid]) }
        return true
    }

    // MARK: - 会话

    func newSession(uid: Int) -> String {
        let token = randHex(24)
        let exp = Int(Date().timeIntervalSince1970) + 30 * 86400
        exec("INSERT INTO sessions(token,uid,exp) VALUES(?,?,?)", [token, uid, exp])
        return token
    }

    func sessionUser(_ token: String) -> Int? {
        guard !token.isEmpty else { return nil }
        let rows = self.rows("SELECT uid,exp FROM sessions WHERE token=?", [token])
        guard let r = rows.first, let uid = r["uid"] as? Int, let exp = r["exp"] as? Int else { return nil }
        if exp < Int(Date().timeIntervalSince1970) {
            exec("DELETE FROM sessions WHERE token=?", [token])
            return nil
        }
        return uid
    }

    func deleteSession(_ token: String) {
        exec("DELETE FROM sessions WHERE token=?", [token])
    }

    // MARK: - 历史

    func addHistory(uid: Int, title: String, src: String, ep: String,
                    epi: Int, epurl: String, cover: String) {
        let now = Int(Date().timeIntervalSince1970)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let day = df.string(from: Date())

        let exist = rows("SELECT id FROM history WHERE uid=? AND title=? AND day=?",
                         [uid, title, day])
        if let r = exist.first, let hid = r["id"] as? Int {
            exec("UPDATE history SET ts=?,ep=?,epi=?,epurl=?,src=?,cover=? WHERE id=?",
                 [now, ep, epi, epurl, src, cover, hid])
        } else {
            exec("""
                 INSERT INTO history(uid,title,src,ep,epi,epurl,cover,ts,day)
                 VALUES(?,?,?,?,?,?,?,?,?)
                 """, [uid, title, src, ep, epi, epurl, cover, now, day])
        }
    }

    func historyDays(uid: Int) -> [[String: Any]] {
        let rows = self.rows("""
            SELECT id,title,src,ep,epi,cover,ts,day,epurl FROM history
            WHERE uid=? ORDER BY ts DESC LIMIT 300
            """, [uid])
        var days: [[String: Any]] = []
        var index: [String: Int] = [:]
        for r in rows {
            let day = (r["day"] as? String) ?? ""
            var items = days.first(where: { ($0["day"] as? String) == day })?["items"] as? [[String: Any]]
            if items == nil {
                items = []
                index[day] = days.count
                days.append(["day": day, "items": []])
            }
            var m: [String: Any] = [
                "title": r["title"] ?? "",
                "src": r["src"] ?? "",
                "ep": r["ep"] ?? "",
                "epi": r["epi"] ?? 0,
                "cover": r["cover"] ?? "",
                "ts": r["ts"] ?? 0,
                "epurl": r["epurl"] ?? "",
            ]
            m["id"] = r["id"] ?? 0
            items!.append(m)
            days[index[day]!]["items"] = items!
        }
        return days
    }

    func deleteHistory(uid: Int, id: Int) {
        exec("DELETE FROM history WHERE uid=? AND id=?", [uid, id])
    }

    func clearHistory(uid: Int) {
        exec("DELETE FROM history WHERE uid=?", [uid])
    }

    // MARK: - 搜索记录

    func searchLog(uid: Int, kw: String) {
        let k = kw.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.isEmpty { return }
        exec("DELETE FROM searches WHERE uid=? AND kw=?", [uid, k])
        exec("INSERT INTO searches(uid,kw,ts) VALUES(?,?,?)",
             [uid, k, Int(Date().timeIntervalSince1970)])
        // 每人最多留 50 条，超了删最旧的
        exec("""
             DELETE FROM searches WHERE uid=? AND id NOT IN (
                 SELECT id FROM searches WHERE uid=? ORDER BY ts DESC LIMIT 50
             )
             """, [uid, uid])
    }

    func searchList(uid: Int) -> [[String: Any]] {
        rows("SELECT id,kw,ts FROM searches WHERE uid=? ORDER BY ts DESC LIMIT 50", [uid])
            .map { ["id": $0["id"] ?? 0, "kw": $0["kw"] ?? "", "ts": $0["ts"] ?? 0] }
    }

    func searchDel(uid: Int, id: Int) {
        exec("DELETE FROM searches WHERE uid=? AND id=?", [uid, id])
    }

    func searchClear(uid: Int) {
        exec("DELETE FROM searches WHERE uid=?", [uid])
    }

    // MARK: - 进度

    func saveProgress(uid: Int, key: String, title: String, src: String, cover: String,
                      epi: Int, epname: String, pos: Double, dur: Double) {
        exec("""
             INSERT INTO progress(uid,vkey,title,src,cover,epi,epname,pos,dur,ts)
             VALUES(?,?,?,?,?,?,?,?,?,?)
             ON CONFLICT(uid,vkey) DO UPDATE SET
                title=excluded.title, src=excluded.src, cover=excluded.cover,
                epi=excluded.epi, epname=excluded.epname, pos=excluded.pos,
                dur=excluded.dur, ts=excluded.ts
             """, [uid, key, title, src, cover, epi, epname, pos, dur,
                   Int(Date().timeIntervalSince1970)])
    }

    func progress(uid: Int, key: String) -> [String: Any]? {
        let rows = self.rows("""
            SELECT vkey,title,src,cover,epi,epname,pos,dur,ts FROM progress
            WHERE uid=? AND vkey=?
            """, [uid, key])
        guard let r = rows.first else { return nil }
        return [
            "key": r["vkey"] ?? "",
            "title": r["title"] ?? "",
            "src": r["src"] ?? "",
            "cover": r["cover"] ?? "",
            "epi": r["epi"] ?? 0,
            "epname": r["epname"] ?? "",
            "pos": r["pos"] ?? 0,
            "dur": r["dur"] ?? 0,
            "ts": r["ts"] ?? 0,
        ]
    }

    // MARK: - 收藏

    func toggleFav(uid: Int, key: String, title: String, src: String,
                   cover: String, remark: String, url: String) -> Bool {
        let rows = self.rows("SELECT ts FROM favs WHERE uid=? AND vkey=?", [uid, key])
        if !rows.isEmpty {
            exec("DELETE FROM favs WHERE uid=? AND vkey=?", [uid, key])
            return false
        }
        exec("""
             INSERT INTO favs(uid,vkey,title,src,cover,remark,url,ts)
             VALUES(?,?,?,?,?,?,?,?)
             """, [uid, key, title, src, cover, remark, url,
                   Int(Date().timeIntervalSince1970)])
        return true
    }

    func isFav(uid: Int, key: String) -> Bool {
        !rows("SELECT ts FROM favs WHERE uid=? AND vkey=?", [uid, key]).isEmpty
    }

    func favs(uid: Int) -> [[String: Any]] {
        rows("""
             SELECT vkey,title,src,cover,remark,url,ts FROM favs
             WHERE uid=? ORDER BY ts DESC LIMIT 500
             """, [uid]).map { r in
            [
                "key": r["vkey"] ?? "",
                "title": r["title"] ?? "",
                "src": r["src"] ?? "",
                "cover": r["cover"] ?? "",
                "remark": r["remark"] ?? "",
                "url": r["url"] ?? "",
                "ts": r["ts"] ?? 0,
            ]
        }
    }
}
