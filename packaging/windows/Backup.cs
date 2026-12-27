// Offline companion to FileDeviceKeyStore, JsonServerRepository and
// JsonRuleRepository. Compile with the Windows .NET Framework x64 compiler.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using JsonMap = System.Collections.Generic.Dictionary<string, object>;

internal static class Backup
{
    const string Title = "云弦 · 备份与恢复";
    const string ClientMutex = @"Local\YunxianClient.SingleInstance.v1";
    const int Limit = 16 * 1024 * 1024;
    static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
    static readonly byte[] Entropy = Utf8.GetBytes("yunxian.backup.v1");
    static readonly JavaScriptSerializer Json = new JavaScriptSerializer {
        MaxJsonLength = Limit, RecursionLimit = 16
    };

    // The archive has named sections, never arbitrary paths. Each device key
    // stays in the client's encrypted YXK1 format inside the protected archive.
    sealed class Snapshot
    {
        public int schema { get; set; }
        public string servers { get; set; }
        public string rules { get; set; }
        public JsonMap preferences { get; set; }
        public Dictionary<string, string> keys { get; set; }
    }

    sealed class Refused : Exception
    {
        public Refused(string message) : base(message) {}
    }

    static void Require(bool ok)
    {
        if (!ok) throw new Refused("文件损坏、内容不完整或版本不兼容。请检查配置和备份来源。");
    }

    static string root, prefs;
    static bool recoveredRules;

    [STAThread]
    static int Main(string[] args)
    {
        bool interactive = args.Length == 0;
        Mutex mutex = null;
        try {
            var isolated = Environment.GetEnvironmentVariable("YUNXIAN_APP_DATA");
            bool created;
            mutex = new Mutex(false, ClientMutex, out created);
            if (!created) throw new Refused("请从托盘退出云弦，并等其他维护操作结束后重试。");
            bool restore;
            string path;
            if (interactive) {
                Application.EnableVisualStyles();
                if (!Choose(out restore, out path)) return 0;
            } else {
                if (args.Length != 2 || (args[0] != "--backup" && args[0] != "--restore")) return 2;
                restore = args[0] == "--restore";
                path = args[1];
            }
            path = Path.GetFullPath(path);
            if (!String.Equals(Path.GetExtension(path), ".yxbak", StringComparison.OrdinalIgnoreCase)
                || path.Substring(Path.GetPathRoot(path).Length).Contains(":"))
                throw new Refused("请使用扩展名为 .yxbak 的备份文件。");
            root = Path.GetFullPath(isolated ?? Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Yunxian"));
            // path_provider_windows uses Runner.rc ProductName without a CompanyName.
            prefs = Path.Combine(isolated == null ? Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "云弦") : root,
                "shared_preferences.json");
            var instanceLock = Path.Combine(root, "instance.lock");
            CheckPath(instanceLock);
            Directory.CreateDirectory(root);
            using (File.Open(instanceLock, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None)) {
                foreach (var suffix in new[] { "", ".bak" })
                    if (CheckPath(Path.Combine(root, "system-recovery.json" + suffix)))
                        throw new Refused("系统设置仍待恢复。请打开云弦完成恢复，再从托盘退出。");
                if (restore) Restore(path);
                else Export(path);
            }
            if (interactive) MessageBox.Show(restore ? "恢复完成。现在可以打开云弦。" :
                (recoveredRules ? "规则主文件不可用，已使用上一份有效规则。\r\n" : "") +
                "备份已加密保存。请妥善保管，仅限本机当前 Windows 用户恢复。", Title);
            return 0;
        } catch (Exception error) {
            string message = error is Refused ? error.Message :
                error is CryptographicException ? "无法解密。请使用备份时的电脑和 Windows 账户，并检查文件是否完整。" :
                "操作未完成。请检查配置格式、设备密钥、文件权限、可用空间及云弦是否已退出。";
            // Never echo a JSON parser error, machine name, file path or key reference.
            if (interactive) MessageBox.Show(message, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            else Console.Error.WriteLine(message);
            return 1;
        } finally { if (mutex != null) mutex.Dispose(); }
    }

    static bool Choose(out bool restore, out string path)
    {
        restore = false;
        path = null;
        using (var dialog = new Form { Text = Title, Font = SystemFonts.MessageBoxFont,
            StartPosition = FormStartPosition.CenterScreen, FormBorderStyle = FormBorderStyle.FixedDialog,
            MinimizeBox = false, MaximizeBox = false, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink }) {
            var panel = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.TopDown,
                WrapContents = false, Padding = new Padding(16) };
            panel.Controls.Add(new Label { AutoSize = true, Text =
                "请先从托盘退出云弦。备份只能由本机当前 Windows 用户恢复。\r\n\r\n" +
                "包含服务器与已加密的设备密钥、规则、主题、自动重连、\r\n" +
                "服务器选择方式和额度设置。保留本机自启、登录连接、\r\n" +
                "统计保留期和流量历史。\r\n" });
            var buttons = new FlowLayoutPanel { AutoSize = true, WrapContents = false };
            buttons.Controls.Add(new Button { Text = "新建备份…", AutoSize = true, DialogResult = DialogResult.Yes });
            buttons.Controls.Add(new Button { Text = "从备份恢复…", AutoSize = true, DialogResult = DialogResult.No });
            panel.Controls.Add(buttons);
            dialog.Controls.Add(panel);
            var result = dialog.ShowDialog();
            if (result != DialogResult.Yes && result != DialogResult.No) return false;
            restore = result == DialogResult.No;
        }
        using (FileDialog picker = restore ? (FileDialog)new OpenFileDialog() :
            new SaveFileDialog { FileName = "云弦-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".yxbak" }) {
            picker.Filter = "云弦加密备份 (*.yxbak)|*.yxbak";
            picker.DefaultExt = "yxbak";
            if (picker.ShowDialog() != DialogResult.OK) return false;
            path = picker.FileName;
        }
        return !restore || MessageBox.Show(
            "备份中包含的项目将覆盖本机对应配置。建议先备份当前配置。确定恢复吗？",
            Title, MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) == DialogResult.Yes;
    }

    // Treat access errors as failures, never as missing files. Reject directory
    // junctions and file symlinks instead of following them into another profile.
    static bool CheckPath(string path)
    {
        string parent = Path.GetDirectoryName(path);
        if (!String.IsNullOrEmpty(parent) && !CheckPath(parent)) return false;
        try {
            Require((File.GetAttributes(path) & FileAttributes.ReparsePoint) == 0);
            return true;
        } catch (FileNotFoundException) { return false; }
        catch (DirectoryNotFoundException) { return false; }
    }

    static byte[] Read(string path, int limit)
    {
        Require(CheckPath(path));
        using (var file = File.OpenRead(path)) {
            Require(file.Length > 0 && file.Length <= limit);
            using (var reader = new BinaryReader(file)) return reader.ReadBytes((int)file.Length);
        }
    }

    static string Optional(string path)
    {
        return CheckPath(path) ? Utf8.GetString(Read(path, Limit / 4)).TrimStart('\uFEFF') : null;
    }

    // JavaScriptSerializer also accepts JavaScript literals such as {rules:[]}.
    // Never copy those into a file which Dart's jsonDecode cannot open.
    static readonly Regex JsonTokens = new Regex(
        @"\G(?:[ \t\n\r]+|[{}\[\],:]|true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[Ee][+-]?[0-9]+)?|" +
        @"""(?>[^""\\\x00-\x1f]+|\\(?:[""\\/bfnrt]|u[0-9a-fA-F]{4}))*"")");

    static JsonMap Parse(string value)
    {
        Require(Utf8.GetByteCount(value) <= Limit / 4);
        int end = 0;
        char last = ' ';
        // Do not retain a MatchCollection proportional to the input size.
        for (Match token = JsonTokens.Match(value); token.Success; token = token.NextMatch()) {
            end = token.Index + token.Length;
            char current = value[token.Index];
            if (Char.IsWhiteSpace(current)) continue;
            if (current == ':') Require(last == '"');
            if (current == ']' || current == '}') Require(last != ',');
            if (":,]}".IndexOf(current) < 0) Require(last == ' ' || "[{,:".IndexOf(last) >= 0);
            last = current;
        }
        Require(end == value.Length);
        try {
            var map = Json.DeserializeObject(value) as JsonMap;
            Require(map != null);
            return map;
        } catch (ArgumentException) { throw new Refused("配置 JSON 无法读取。"); }
        catch (InvalidOperationException) { throw new Refused("配置 JSON 无法读取。"); }
        catch (FormatException) { throw new Refused("配置 JSON 无法读取。"); }
    }

    static object Field(JsonMap data, string name)
    {
        object value;
        return data.TryGetValue(name, out value) ? value : null;
    }

    static IEnumerable<JsonMap> Records(JsonMap data, string field)
    {
        Require(Field(data, "schema") == null || Equals(data["schema"], 1));
        var rows = Field(data, field) as object[];
        Require(rows != null);
        var ids = new HashSet<string>();
        foreach (var row in rows) {
            var record = row as JsonMap;
            Require(record != null);
            var id = Field(record, "id") as string;
            Require(!String.IsNullOrWhiteSpace(id) && ids.Add(id));
            yield return record;
        }
    }

    static void ValidateEndpoint(string endpoint)
    {
        var match = Regex.Match(endpoint, @"\A(?:\[([0-9a-fA-F:.]+)\]|([A-Za-z0-9.-]+)):([0-9]+)\z");
        ushort port;
        Require(match.Success && UInt16.TryParse(match.Groups[3].Value, out port) && port > 0);
        if (match.Groups[1].Success) {
            IPAddress ip;
            Require(IPAddress.TryParse(match.Groups[1].Value, out ip) && ip.AddressFamily == AddressFamily.InterNetworkV6);
        } else {
            Require(Regex.IsMatch(match.Groups[2].Value,
                @"\A[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?)*\.?\z"));
        }
    }

    static AddressFamily CidrFamily(object value)
    {
        var parts = (value as string ?? "").Split('/');
        Require(parts.Length == 2 && Regex.IsMatch(parts[1], @"\A[0-9]+\z"));
        IPAddress ip;
        Require(IPAddress.TryParse(parts[0], out ip));
        bool v4 = ip.AddressFamily == AddressFamily.InterNetwork;
        // IPAddress.TryParse accepts abbreviated legacy forms such as "10".
        if (v4) Require(ip.ToString() == parts[0]);
        int prefix;
        Require(Int32.TryParse(parts[1], out prefix) && prefix <= (v4 ? 32 : 128));
        return ip.AddressFamily;
    }

    static HashSet<string> References(string servers)
    {
        var refs = new HashSet<string>();
        if (servers == null) return refs;
        var data = Parse(servers);
        Require(!data.Keys.Except(new[] { "schema", "servers" }).Any());
        foreach (var server in Records(data, "servers")) {
            // ServerProfile.toJson is the allowlist. Reject unexpected fields
            // rather than passing unknown credentials through a restore.
            Require(!server.Keys.Except(new[] { "id", "label", "endpoint", "publicKey", "deviceId", "keyRef",
                "addresses", "allowedRoutes", "dns", "country", "healthCheckUrl", "mtu", "persistentKeepalive" }).Any());
            foreach (string name in new[] { "label", "endpoint", "publicKey", "deviceId", "keyRef" })
                Require(!String.IsNullOrWhiteSpace(Field(server, name) as string));
            ValidateEndpoint((string)server["endpoint"]);
            var pub = (string)server["publicKey"];
            Require(Regex.IsMatch(pub, @"\A[A-Za-z0-9+/]{43}=\z") && Convert.FromBase64String(pub).Any(b => b != 0));
            var addresses = Field(server, "addresses") as object[];
            Require(addresses != null && addresses.Length > 0 &&
                addresses.Select(CidrFamily).Distinct().Count() == addresses.Length);
            if (Field(server, "allowedRoutes") != null) {
                Require(server["allowedRoutes"] is object[]);
                foreach (var route in (object[])server["allowedRoutes"]) CidrFamily(route);
            }
            if (Field(server, "dns") != null)
                Require(server["dns"] is object[] && ((object[])server["dns"]).All(entry => entry is string));
            if (Field(server, "country") != null) Require(server["country"] is string);
            if (Field(server, "healthCheckUrl") != null) {
                Uri url;
                Require(Uri.TryCreate(server["healthCheckUrl"] as string, UriKind.Absolute, out url) &&
                    (url.Scheme == "https" || url.Scheme == "http") && url.UserInfo.Length == 0);
            }
            foreach (string name in new[] { "mtu", "persistentKeepalive" })
                if (Field(server, name) != null) Require(server[name] is int && (int)server[name] >= 0);
            var key = (string)server["keyRef"];
            Require(Regex.IsMatch(key, @"\A[A-Za-z0-9_-][A-Za-z0-9_.-]*\z") &&
                !Regex.IsMatch(key, @"\A(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\.|\z)", RegexOptions.IgnoreCase));
            refs.Add(key);
        }
        Require(refs.Count <= 256 && refs.Distinct(StringComparer.OrdinalIgnoreCase).Count() == refs.Count);
        return refs;
    }

    static string KeyPath(string key) { return Path.Combine(root, "keys", key + ".key"); }

    // Mirror PolicyRuleSet.fromJson and the domain/process normalization in
    // domain/rules.dart before replacing either generation on the target.
    static void ValidateRules(string text)
    {
        if (text == null) return;
        var data = Parse(text);
        Require(!data.Keys.Except(new[] { "schema", "version", "updatedAt", "rules" }).Any());
        var version = Field(data, "version");
        if (version != null) Require((version is int || version is long) && Convert.ToInt64(version) >= 0);
        if (Field(data, "updatedAt") != null) Require(data["updatedAt"] is string);
        var seen = new HashSet<string>();
        foreach (var rule in Records(data, "rules")) {
            Require(!rule.Keys.Except(new[] { "id", "kind", "action", "target", "match", "enabled", "note" }).Any());
            string target = Field(rule, "target") as string;
            Require(!String.IsNullOrWhiteSpace(target));
            target = target.Trim().ToLowerInvariant();
            if (Field(rule, "enabled") != null) Require(rule["enabled"] is bool);
            if (Field(rule, "note") != null) Require(rule["note"] is string);
            var match = Field(rule, "match") ?? "suffix";
            Require(Equals(match, "exact") || Equals(match, "suffix") || Equals(match, "keyword"));
            bool app = Equals(Field(rule, "kind"), "app");
            var action = Field(rule, "action");
            Require(Equals(action, "server") || Equals(action, "direct") || (app && Equals(action, "default")));
            if (app) {
                if (target.Length > 1 && target[0] == '"' && target[target.Length - 1] == '"')
                    target = target.Substring(1, target.Length - 2);
                target = target.Split('\\', '/').Last().Trim();
                Require(target.Length > 0 && target.Length <= 260 && !Regex.IsMatch(target, @"[\x00-\x1f<>:""|?*,]"));
                if (!target.EndsWith(".exe") && !target.EndsWith(".com")) target += ".exe";
                Require(seen.Add("app:" + target));
            } else {
                Require(Equals(Field(rule, "kind"), "domain"));
                if (target.StartsWith("*.")) target = target.Substring(2);
                if (target.StartsWith(".")) target = target.Substring(1);
                if (target.EndsWith(".")) target = target.Substring(0, target.Length - 1);
                Require(target.Length <= 253 && !target.Contains("..") &&
                    (Equals(match, "keyword") || target.Contains(".") || target == "localhost") &&
                    Regex.IsMatch(target, @"\A[a-z0-9]([a-z0-9.-]*[a-z0-9])?\z"));
                Require(seen.Add("domain:" + match + ":" + target));
            }
        }
    }

    static string ReadRules()
    {
        var path = Path.Combine(root, "rules.json");
        if (CheckPath(path)) {
            try {
                var primary = Optional(path);
                ValidateRules(primary);
                return primary;
            } catch (Refused) { if (!CheckPath(path + ".bak")) throw; }
            catch (DecoderFallbackException) { if (!CheckPath(path + ".bak")) throw; }
        }
        var backup = Optional(path + ".bak");
        recoveredRules = backup != null;
        return backup; // Validate() checks this generation before export.
    }

    static void Validate(Snapshot data)
    {
        Require(data.schema == 1 && data.keys != null && data.preferences != null);
        Require(data.servers != null || data.rules != null || data.preferences.Count > 0);
        var refs = References(data.servers);
        Require(refs.SetEquals(data.keys.Keys));
        foreach (var key in refs) {
            var bytes = Convert.FromBase64String(data.keys[key]);
            Require(bytes.Length > 20 && bytes.Length <= 4096 && Utf8.GetString(bytes, 0, 4) == "YXK1");
            var raw = ProtectedData.Unprotect(bytes.Skip(4).ToArray(), Utf8.GetBytes("yunxian.device-key.v1"),
                DataProtectionScope.CurrentUser);
            try { Require(raw.Length == 32); }
            finally { Array.Clear(raw, 0, raw.Length); }
        }
        ValidateRules(data.rules);
        foreach (var pair in data.preferences) {
            switch (pair.Key) {
            case "flutter.dark":
            case "flutter.tun":
            case "flutter.proxy":
            case "flutter.lanPreference":
            case "flutter.autoReconnect": Require(pair.Value is bool); break;
            case "flutter.mode":
                Require(new[] { "rule", "global", "direct" }.Contains(pair.Value as string)); break;
            case "flutter.serverSelection":
                Require(new[] { "manual", "auto", "failover" }.Contains(pair.Value as string)); break;
            case "flutter.monthlyQuotaGB":
                Require(pair.Value is int && (int)pair.Value >= 0 && (int)pair.Value <= 1000000); break;
            default: Require(false); break;
            }
        }
    }

    static void Export(string path)
    {
        if (CheckPath(path)) throw new Refused("已存在同名文件。请改用新的备份文件名。");
        var data = new Snapshot {
            schema = 1, servers = Optional(Path.Combine(root, "servers.json")),
            rules = ReadRules(),
            keys = new Dictionary<string, string>(), preferences = new JsonMap()
        };
        foreach (var key in References(data.servers))
            data.keys.Add(key, Convert.ToBase64String(Read(KeyPath(key), 4096)));
        var local = Parse(Optional(prefs) ?? "{}");
        foreach (string key in new[] {
            "flutter.dark", "flutter.autoReconnect", "flutter.serverSelection", "flutter.monthlyQuotaGB",
            "flutter.tun", "flutter.proxy", "flutter.lanPreference", "flutter.mode"
        })
            if (local.ContainsKey(key)) data.preferences.Add(key, local[key]);
        if (data.servers == null && data.rules == null && data.preferences.Count == 0)
            throw new Refused("尚无可备份的配置。");
        Validate(data);
        // Both scopes have to unlock. Even a roaming profile cannot carry the
        // encrypted current-user archive to a different Windows installation.
        var encoded = Utf8.GetBytes(Json.Serialize(data));
        var wrapped = ProtectedData.Protect(encoded, Entropy, DataProtectionScope.CurrentUser);
        var output = ProtectedData.Protect(wrapped, Entropy, DataProtectionScope.LocalMachine);
        Require(output.Length <= Limit);
        var temp = path + "." + Guid.NewGuid().ToString("N");
        try {
            WriteNew(temp, output);
            File.Move(temp, path);
        }
        finally { File.Delete(temp); }
    }

    static void WriteNew(string path, byte[] bytes)
    {
        using (var file = File.Open(path, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
            file.Write(bytes, 0, bytes.Length);
            file.Flush(true);
        }
    }

    static void Restore(string path)
    {
        var wrapped = ProtectedData.Unprotect(Read(path, Limit), Entropy, DataProtectionScope.LocalMachine);
        var plain = ProtectedData.Unprotect(wrapped, Entropy, DataProtectionScope.CurrentUser);
        var data = Json.Deserialize<Snapshot>(Utf8.GetString(plain));
        Validate(data);
        var files = new List<KeyValuePair<string, byte[]>>();
        foreach (var key in data.keys)
            files.Add(new KeyValuePair<string, byte[]>(KeyPath(key.Key), Convert.FromBase64String(key.Value)));
        if (data.rules != null) {
            var rules = Utf8.GetBytes(data.rules);
            files.Add(new KeyValuePair<string, byte[]>(Path.Combine(root, "rules.json.bak"), rules));
            files.Add(new KeyValuePair<string, byte[]>(Path.Combine(root, "rules.json"), rules));
        }
        if (data.preferences.Count > 0) {
            var local = Parse(Optional(prefs) ?? "{}");
            foreach (var pair in data.preferences) local[pair.Key] = pair.Value;
            files.Add(new KeyValuePair<string, byte[]>(prefs, Utf8.GetBytes(Json.Serialize(local))));
        }
        // Publish the catalog only after every referenced key is in place.
        if (data.servers != null)
            files.Add(new KeyValuePair<string, byte[]>(Path.Combine(root, "servers.json"), Utf8.GetBytes(data.servers)));
        Commit(files);
    }

    static void Commit(List<KeyValuePair<string, byte[]>> files)
    {
        string tag = ".restore-" + Guid.NewGuid().ToString("N");
        var replaced = new Stack<KeyValuePair<string, string>>();
        try {
            foreach (var item in files) {
                string path = item.Key;
                string old = CheckPath(path) ? path + tag + ".old" : null;
                Directory.CreateDirectory(Path.GetDirectoryName(path));
                string temp = path + tag;
                try {
                    WriteNew(temp, item.Value);
                    if (old == null) File.Move(temp, path);
                    else File.Replace(temp, path, old);
                    replaced.Push(new KeyValuePair<string, string>(path, old));
                } finally { File.Delete(temp); }
            }
        } catch {
            bool failed = false;
            foreach (var item in replaced) {
                try {
                    if (item.Value == null) File.Delete(item.Key);
                    else File.Replace(item.Value, item.Key, null);
                } catch { failed = true; }
            }
            if (failed) throw new Refused("恢复中断，部分原文件未能回退。请保留数据目录中的 .restore-*.old 文件，先检查配置。");
            throw;
        }
        bool retained = false;
        foreach (var item in replaced) {
            if (item.Value == null) continue;
            try { File.Delete(item.Value); }
            catch (IOException) { retained = true; }
            catch (UnauthorizedAccessException) { retained = true; }
        }
        if (retained) throw new Refused("配置已恢复，部分旧文件未能清理。请检查数据目录中的 .restore-*.old 文件。");
    }
}
