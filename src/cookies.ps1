# Chromium cookie store helpers: read, decrypt, write, verify.
#
# Uses winsqlite3 (shipped with Windows) for SQLite and the machine's DPAPI key
# from "Local State" for the AES-256-GCM cookie values. No external tools.

$script:CookieNames = @(
  'sessionKey', 'sessionKeyV3', 'sessionKeyLC', 'sessionKeyV3LC',
  'lastActiveOrg', 'routingHint', 'anthropic-device-id', 'activitySessionId',
  'cf_clearance', '__cf_bm', '_cfuvid', '__ssid', 'ajs_user_id',
  'ajs_anonymous_id', 'g_state', '__Host-sessionBinding', '__Host-sessionBindingGrace'
)

# Names the restore chain appends a suffix to. `__Host-sessionBinding` is minted
# as `__Host-sessionBinding<Something>` (Grace today, a new suffix tomorrow) and
# a binding the reader drops is a binding the seed never writes. Prefixes only:
# the host allowlist stays exact.
$script:CookieNamePrefixes = @('__Host-sessionBinding')

# Does this profile's allowlist include the cookie name? Exact names plus the
# binding family by prefix.
function Test-ClaudeCookieName {
  param([string]$Name, [string[]]$Names = $script:CookieNames)
  if (-not $Name) { return $false }
  if ($Names -contains $Name) { return $true }
  foreach ($prefix in $script:CookieNamePrefixes) {
    if ($Name.StartsWith($prefix, [StringComparison]::Ordinal)) { return $true }
  }
  return $false
}

$script:RequiredColumns = @(
  'creation_utc', 'host_key', 'top_frame_site_key', 'name', 'value', 'encrypted_value', 'path',
  'expires_utc', 'is_secure', 'is_httponly', 'last_access_utc', 'has_expires', 'is_persistent',
  'priority', 'samesite', 'source_scheme', 'source_port', 'last_update_utc', 'source_type',
  'has_cross_site_ancestor'
)

# Number of shared-read probes the last Copy-Database made. One is the point of
# the probe (see Copy-Database); tools/capture-ux-test.ps1 asserts it stays one.
$script:DatabaseProbeCount = 0

# This file is also dot-sourced on its own (tools/capture-ux-test.ps1), so the
# sync log is optional here instead of assumed.
function Write-CookieLog {
  param([string]$Text)
  if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) { Write-AppLog $Text }
}

function Initialize-SwitcherNative {
  if ('SwitcherNative' -as [type]) { return }
  Add-Type -AssemblyName System.Security
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

public static class SwitcherNative {
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_close(IntPtr db);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_exec(IntPtr db, byte[] sql, IntPtr callback, IntPtr arg, out IntPtr errmsg);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int nByte, out IntPtr stmt, IntPtr tail);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_bind_int64(IntPtr stmt, int index, long value);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_bind_int(IntPtr stmt, int index, int value);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_bind_text(IntPtr stmt, int index, byte[] value, int nByte, IntPtr destructor);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_bind_blob(IntPtr stmt, int index, byte[] value, int nByte, IntPtr destructor);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_step(IntPtr stmt);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_finalize(IntPtr stmt);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_busy_timeout(IntPtr db, int ms);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_column_count(IntPtr stmt);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern IntPtr sqlite3_column_text(IntPtr stmt, int col);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern IntPtr sqlite3_column_blob(IntPtr stmt, int col);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_column_bytes(IntPtr stmt, int col);
  [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern long sqlite3_column_int64(IntPtr stmt, int col);

  [DllImport("bcrypt.dll", CharSet = CharSet.Unicode)] static extern int BCryptOpenAlgorithmProvider(out IntPtr alg, string id, string impl, int flags);
  [DllImport("bcrypt.dll", CharSet = CharSet.Unicode)] static extern int BCryptSetProperty(IntPtr obj, string name, byte[] value, int size, int flags);
  [DllImport("bcrypt.dll")] static extern int BCryptGenerateSymmetricKey(IntPtr alg, out IntPtr key, IntPtr keyObject, int keyObjectSize, byte[] secret, int secretSize, int flags);
  [DllImport("bcrypt.dll")] static extern int BCryptEncrypt(IntPtr key, byte[] input, int inputSize, ref BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO info, byte[] iv, int ivSize, byte[] output, int outputSize, out int result, int flags);
  [DllImport("bcrypt.dll")] static extern int BCryptDecrypt(IntPtr key, byte[] input, int inputSize, ref BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO info, byte[] iv, int ivSize, byte[] output, int outputSize, out int result, int flags);
  [DllImport("bcrypt.dll")] static extern int BCryptDestroyKey(IntPtr key);
  [DllImport("bcrypt.dll")] static extern int BCryptCloseAlgorithmProvider(IntPtr alg, int flags);

  [StructLayout(LayoutKind.Sequential)]
  public struct BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO {
    public int cbSize; public int dwInfoVersion; public IntPtr pbNonce; public int cbNonce;
    public IntPtr pbAuthData; public int cbAuthData; public IntPtr pbTag; public int cbTag;
    public IntPtr pbMacContext; public int cbMacContext; public int cbAAD; public long cbData; public int dwFlags;
  }

  static byte[] Utf8(string s) { byte[] b = Encoding.UTF8.GetBytes(s); byte[] r = new byte[b.Length + 1]; Buffer.BlockCopy(b, 0, r, 0, b.Length); return r; }

  static string ColumnText(IntPtr stmt, int col) {
    IntPtr pointer = sqlite3_column_text(stmt, col);
    if (pointer == IntPtr.Zero) return "";
    int length = sqlite3_column_bytes(stmt, col);
    byte[] bytes = new byte[length];
    Marshal.Copy(pointer, bytes, 0, length);
    return Encoding.UTF8.GetString(bytes);
  }

  public static string[][] ReadCookies(string path) {
    IntPtr db = IntPtr.Zero;
    if (sqlite3_open_v2(Utf8(path), out db, 1, IntPtr.Zero) != 0) throw new InvalidOperationException("open cookies db failed");
    try {
      sqlite3_busy_timeout(db, 5000);
      string sql = "SELECT host_key,name,path,expires_utc,is_secure,is_httponly,encrypted_value,value,samesite,has_expires,is_persistent FROM cookies WHERE LOWER(host_key) IN ('claude.ai','.claude.ai')";
      IntPtr stmt = IntPtr.Zero;
      byte[] sqlBytes = Utf8(sql);
      if (sqlite3_prepare_v2(db, sqlBytes, sqlBytes.Length - 1, out stmt, IntPtr.Zero) != 0) throw new InvalidOperationException("cookies table missing");
      var rows = new List<string[]>();
      try {
        while (sqlite3_step(stmt) == 100) {
          var row = new string[11];
          for (int i = 0; i < 11; i++) {
            if (i == 6) {
              int size = sqlite3_column_bytes(stmt, i);
              byte[] blob = new byte[size];
              if (size > 0) Marshal.Copy(sqlite3_column_blob(stmt, i), blob, 0, size);
              row[i] = Convert.ToBase64String(blob);
            } else if (i == 3 || i == 8 || i == 9 || i == 10) {
              row[i] = sqlite3_column_int64(stmt, i).ToString();
            } else {
              row[i] = ColumnText(stmt, i);
            }
          }
          rows.Add(row);
        }
      } finally { sqlite3_finalize(stmt); }
      return rows.ToArray();
    } finally { sqlite3_close(db); }
  }

  public static byte[] Unprotect(byte[] data) {
    return ProtectedData.Unprotect(data, null, DataProtectionScope.CurrentUser);
  }

  // One AES-GCM payload: 12-byte nonce + ciphertext + 16-byte tag. v10 and v20
  // share the wire format exactly; only the key and the prefix differ.
  static byte[] GcmPayload(byte[] payload, byte[] key) {
    int nonceLength = 12;
    if (payload.Length < nonceLength + 16) return new byte[0];
    byte[] nonce = new byte[nonceLength];
    Buffer.BlockCopy(payload, 0, nonce, 0, nonceLength);
    int tagLen = 16;
    int dataLen = payload.Length - nonceLength - tagLen;
    byte[] data = new byte[dataLen];
    Buffer.BlockCopy(payload, nonceLength, data, 0, dataLen);
    byte[] tag = new byte[tagLen];
    Buffer.BlockCopy(payload, payload.Length - tagLen, tag, 0, tagLen);
    return Gcm(key, nonce, data, tag, true);
  }

  // A cookie value is sealed under the DPAPI key (v10) or the app-bound key
  // (v20). The blob's own prefix decides the layout, so a store that was half
  // migrated still reads: only the key for that prefix is required.
  public static string DecryptCookie(byte[] blob, byte[] keyV10, byte[] keyV20, string host) {
    if (blob == null || blob.Length < 3) return "";
    int off = 0;
    string version = Encoding.ASCII.GetString(blob, 0, 3);
    if (version == "v10" || version == "v20") off = 3;
    byte[] payload = new byte[blob.Length - off];
    Buffer.BlockCopy(blob, off, payload, 0, payload.Length);
    byte[] plain;
    if (off == 0) {
      plain = ProtectedData.Unprotect(payload, null, DataProtectionScope.CurrentUser);
    } else if (version == "v20") {
      if (keyV20 == null || keyV20.Length == 0) throw new InvalidOperationException("v20 cookie but no app-bound key");
      plain = GcmPayload(payload, keyV20);
    } else {
      if (keyV10 == null || keyV10.Length == 0) throw new InvalidOperationException("v10 cookie but no DPAPI key");
      plain = GcmPayload(payload, keyV10);
    }
    if (plain.Length > 32) {
      byte[] expected;
      using (var sha = SHA256.Create()) expected = sha.ComputeHash(Encoding.UTF8.GetBytes(host));
      bool match = true;
      for (int i = 0; i < 32; i++) if (plain[i] != expected[i]) { match = false; break; }
      if (match) {
        byte[] tail = new byte[plain.Length - 32];
        Buffer.BlockCopy(plain, 32, tail, 0, tail.Length);
        plain = tail;
      }
    }
    return Encoding.UTF8.GetString(plain);
  }

  static byte[] Gcm(byte[] key, byte[] nonce, byte[] data, byte[] tag, bool decrypting) {
    IntPtr alg = IntPtr.Zero, hKey = IntPtr.Zero;
    GCHandle hNonce = GCHandle.Alloc(nonce, GCHandleType.Pinned);
    GCHandle hTag = GCHandle.Alloc(tag, GCHandleType.Pinned);
    try {
      if (BCryptOpenAlgorithmProvider(out alg, "AES", null, 0) != 0) throw new InvalidOperationException("bcrypt open");
      byte[] chain = Encoding.Unicode.GetBytes("ChainingModeGCM\0");
      if (BCryptSetProperty(alg, "ChainingMode", chain, chain.Length, 0) != 0) throw new InvalidOperationException("bcrypt gcm");
      if (BCryptGenerateSymmetricKey(alg, out hKey, IntPtr.Zero, 0, key, key.Length, 0) != 0) throw new InvalidOperationException("bcrypt key");
      var info = new BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO();
      info.cbSize = Marshal.SizeOf(typeof(BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO));
      info.dwInfoVersion = 1;
      info.pbNonce = hNonce.AddrOfPinnedObject();
      info.cbNonce = nonce.Length;
      info.pbTag = hTag.AddrOfPinnedObject();
      info.cbTag = tag.Length;
      byte[] output = new byte[data.Length];
      int written = 0;
      int status = decrypting
        ? BCryptDecrypt(hKey, data, data.Length, ref info, null, 0, output, output.Length, out written, 0)
        : BCryptEncrypt(hKey, data, data.Length, ref info, null, 0, output, output.Length, out written, 0);
      if (status != 0) throw new InvalidOperationException("bcrypt " + (decrypting ? "decrypt " : "encrypt ") + status);
      if (written == output.Length) return output;
      byte[] trimmed = new byte[written];
      Buffer.BlockCopy(output, 0, trimmed, 0, written);
      return trimmed;
    } finally {
      hNonce.Free(); hTag.Free();
      if (hKey != IntPtr.Zero) BCryptDestroyKey(hKey);
      if (alg != IntPtr.Zero) BCryptCloseAlgorithmProvider(alg, 0);
    }
  }

  // v10 + nonce + ciphertext + tag, with the host hash prefix Chromium expects.
  // v20 shares the layout byte for byte; `appBound` only changes the tag, so a
  // seeded store matches the scheme it claims and reads back through the other
  // key instead of silently succeeding with the wrong one.
  public static byte[] EncryptCookie(byte[] key, string host, string value, bool appBound) {
    byte[] domainHash;
    using (var sha = SHA256.Create()) domainHash = sha.ComputeHash(Encoding.UTF8.GetBytes(host));
    byte[] valBytes = Encoding.UTF8.GetBytes(value);
    byte[] plain = new byte[32 + valBytes.Length];
    Buffer.BlockCopy(domainHash, 0, plain, 0, 32);
    Buffer.BlockCopy(valBytes, 0, plain, 32, valBytes.Length);
    int nonceLength = 12;
    byte[] nonce = new byte[nonceLength];
    using (var rng = RandomNumberGenerator.Create()) { rng.GetBytes(nonce); }
    byte[] tag = new byte[16];
    byte[] cipher = Gcm(key, nonce, plain, tag, false);
    byte[] result = new byte[3 + nonceLength + cipher.Length + 16];
    result[0] = (byte)'v'; result[1] = (byte)(appBound ? '2' : '1'); result[2] = (byte)'0';
    Buffer.BlockCopy(nonce, 0, result, 3, nonceLength);
    Buffer.BlockCopy(cipher, 0, result, 3 + nonceLength, cipher.Length);
    Buffer.BlockCopy(tag, 0, result, 3 + nonceLength + cipher.Length, 16);
    return result;
  }

  // Empty string means the table can take the INSERT; otherwise the missing columns.
  public static string SchemaProblem(string dbPath) {
    IntPtr db = IntPtr.Zero;
    if (sqlite3_open_v2(Utf8(dbPath), out db, 1, IntPtr.Zero) != 0) return "unreadable";
    try {
      sqlite3_busy_timeout(db, 5000);
      IntPtr stmt = IntPtr.Zero;
      byte[] sql = Utf8("PRAGMA table_info(cookies)");
      if (sqlite3_prepare_v2(db, sql, sql.Length - 1, out stmt, IntPtr.Zero) != 0) return "no cookies table";
      var have = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
      try {
        while (sqlite3_step(stmt) == 100) {
          string name = ColumnText(stmt, 1);
          if (!String.IsNullOrEmpty(name)) have.Add(name);
        }
      } finally { sqlite3_finalize(stmt); }
      string[] required = new string[] {
        "creation_utc","host_key","top_frame_site_key","name","value","encrypted_value","path",
        "expires_utc","is_secure","is_httponly","last_access_utc","has_expires","is_persistent",
        "priority","samesite","source_scheme","source_port","last_update_utc","source_type","has_cross_site_ancestor"
      };
      var missing = new List<string>();
      foreach (string column in required) if (!have.Contains(column)) missing.Add(column);
      return string.Join(",", missing);
    } finally { sqlite3_close(db); }
  }

  // Rows in the store under the Claude hosts, before any decryption. Used by the
  // checks as independent evidence of what a store holds.
  public static int CountCookies(string dbPath) {
    IntPtr db = IntPtr.Zero;
    if (sqlite3_open_v2(Utf8(dbPath), out db, 1, IntPtr.Zero) != 0) return -1;
    try {
      sqlite3_busy_timeout(db, 5000);
      IntPtr stmt = IntPtr.Zero;
      byte[] sql = Utf8("SELECT COUNT(*) FROM cookies WHERE LOWER(host_key) IN ('claude.ai','.claude.ai')");
      if (sqlite3_prepare_v2(db, sql, sql.Length - 1, out stmt, IntPtr.Zero) != 0) return -1;
      try {
        if (sqlite3_step(stmt) != 100) return -1;
        return (int)sqlite3_column_int64(stmt, 0);
      } finally { sqlite3_finalize(stmt); }
    } finally { sqlite3_close(db); }
  }

  // Runs one SQL statement. Tests use it to switch a store into WAL mode and to
  // stage a row the main file does not hold yet.
  public static int Exec(string dbPath, string sql) {
    IntPtr db = IntPtr.Zero;
    if (sqlite3_open_v2(Utf8(dbPath), out db, 1, IntPtr.Zero) != 0) return -1;
    try {
      sqlite3_busy_timeout(db, 5000);
      IntPtr err;
      return sqlite3_exec(db, Utf8(sql), IntPtr.Zero, IntPtr.Zero, out err);
    } finally { sqlite3_close(db); }
  }

  // A connection that stays open, so a test can keep pages in the WAL instead of
  // letting the close checkpoint them.
  public static IntPtr Open(string dbPath) {
    IntPtr db = IntPtr.Zero;
    if (sqlite3_open_v2(Utf8(dbPath), out db, 2, IntPtr.Zero) != 0) return IntPtr.Zero;
    sqlite3_busy_timeout(db, 5000);
    return db;
  }

  public static int ExecHandle(IntPtr db, string sql) {
    IntPtr err;
    return sqlite3_exec(db, Utf8(sql), IntPtr.Zero, IntPtr.Zero, out err);
  }

  public static void Close(IntPtr db) {
    if (db != IntPtr.Zero) sqlite3_close(db);
  }

  // Returns the decrypted value together with the stored metadata that the
  // reader must preserve: {host, value, samesite, has_expires, is_persistent,
  // expires_utc}. Null means the row is absent.
  public static string[] ReadCookie(string dbPath, string name, byte[] keyV10, byte[] keyV20, string host) {
    IntPtr db = IntPtr.Zero;
    if (sqlite3_open_v2(Utf8(dbPath), out db, 1, IntPtr.Zero) != 0) return null;
    try {
      IntPtr stmt = IntPtr.Zero;
      string sqlText = String.IsNullOrEmpty(host)
        ? "SELECT host_key,encrypted_value,value,samesite,has_expires,is_persistent,expires_utc FROM cookies WHERE name=?1 LIMIT 1"
        : "SELECT host_key,encrypted_value,value,samesite,has_expires,is_persistent,expires_utc FROM cookies WHERE name=?1 AND LOWER(host_key)=LOWER(?2) LIMIT 1";
      byte[] sql = Utf8(sqlText);
      if (sqlite3_prepare_v2(db, sql, sql.Length - 1, out stmt, IntPtr.Zero) != 0) return null;
      try {
        byte[] nameBytes = Encoding.UTF8.GetBytes(name);
        sqlite3_bind_text(stmt, 1, nameBytes, nameBytes.Length, new IntPtr(-1));
        if (!String.IsNullOrEmpty(host)) {
          byte[] hostBytes = Encoding.UTF8.GetBytes(host);
          sqlite3_bind_text(stmt, 2, hostBytes, hostBytes.Length, new IntPtr(-1));
        }
        if (sqlite3_step(stmt) != 100) return null;
        string rowHost = ColumnText(stmt, 0);
        string value;
        int size = sqlite3_column_bytes(stmt, 1);
        if (size > 0) {
          byte[] blob = new byte[size];
          Marshal.Copy(sqlite3_column_blob(stmt, 1), blob, 0, size);
          value = DecryptCookie(blob, keyV10, keyV20, rowHost);
        } else {
          value = ColumnText(stmt, 2);
        }
        return new string[] {
          rowHost,
          value,
          sqlite3_column_int64(stmt, 3).ToString(),
          sqlite3_column_int64(stmt, 4).ToString(),
          sqlite3_column_int64(stmt, 5).ToString(),
          sqlite3_column_int64(stmt, 6).ToString()
        };
      } finally { sqlite3_finalize(stmt); }
    } finally { sqlite3_close(db); }
  }

  // Compatibility overloads: the v10 layout is what older callers assume.
  public static byte[] EncryptCookie(byte[] key, string host, string value) {
    return EncryptCookie(key, host, value, false);
  }

  public static string DecryptV10(byte[] blob, byte[] key, string host) {
    return DecryptCookie(blob, key, null, host);
  }

  public static void WriteCookies(string dbPath, string[] domains, string[] names, string[] paths, byte[][] encrypted, int[] secure, int[] httpOnly, int[] sameSite, long[] expiresUs, int[] hasExpires, int[] isPersistent, long nowUs) {
    IntPtr db = IntPtr.Zero;
    if (sqlite3_open_v2(Utf8(dbPath), out db, 6, IntPtr.Zero) != 0) throw new InvalidOperationException("open cookies db failed");
    try {
      sqlite3_busy_timeout(db, 5000);
      IntPtr err;
      string init = "BEGIN TRANSACTION; CREATE TABLE IF NOT EXISTS cookies(creation_utc INTEGER NOT NULL,host_key TEXT NOT NULL,top_frame_site_key TEXT NOT NULL,name TEXT NOT NULL,value TEXT NOT NULL,encrypted_value BLOB NOT NULL,path TEXT NOT NULL,expires_utc INTEGER NOT NULL,is_secure INTEGER NOT NULL,is_httponly INTEGER NOT NULL,last_access_utc INTEGER NOT NULL,has_expires INTEGER NOT NULL,is_persistent INTEGER NOT NULL,priority INTEGER NOT NULL,samesite INTEGER NOT NULL,source_scheme INTEGER NOT NULL,source_port INTEGER NOT NULL,last_update_utc INTEGER NOT NULL,source_type INTEGER NOT NULL,has_cross_site_ancestor INTEGER NOT NULL); DELETE FROM cookies WHERE LOWER(host_key) IN ('claude.ai','.claude.ai');";
      if (sqlite3_exec(db, Utf8(init), IntPtr.Zero, IntPtr.Zero, out err) != 0) throw new InvalidOperationException("clear old cookies failed");
      string sql = "INSERT INTO cookies (creation_utc, host_key, top_frame_site_key, name, value, encrypted_value, path, expires_utc, is_secure, is_httponly, last_access_utc, has_expires, is_persistent, priority, samesite, source_scheme, source_port, last_update_utc, source_type, has_cross_site_ancestor) VALUES (?1, ?2, '', ?3, '', ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, 1, ?12, 2, 443, ?13, 1, 1);";
      for (int i = 0; i < names.Length; i++) {
        IntPtr stmt = IntPtr.Zero;
        byte[] sqlBytes = Utf8(sql);
        if (sqlite3_prepare_v2(db, sqlBytes, sqlBytes.Length - 1, out stmt, IntPtr.Zero) != 0) throw new InvalidOperationException("prepare insert failed");
        try {
          byte[] hostBytes = Encoding.UTF8.GetBytes(domains[i]);
          byte[] nameBytes = Encoding.UTF8.GetBytes(names[i]);
          byte[] pathBytes = Encoding.UTF8.GetBytes(paths[i]);
          sqlite3_bind_int64(stmt, 1, nowUs + i);
          sqlite3_bind_text(stmt, 2, hostBytes, hostBytes.Length, new IntPtr(-1));
          sqlite3_bind_text(stmt, 3, nameBytes, nameBytes.Length, new IntPtr(-1));
          sqlite3_bind_blob(stmt, 4, encrypted[i], encrypted[i].Length, new IntPtr(-1));
          sqlite3_bind_text(stmt, 5, pathBytes, pathBytes.Length, new IntPtr(-1));
          sqlite3_bind_int64(stmt, 6, expiresUs[i]);
          sqlite3_bind_int(stmt, 7, secure[i]);
          sqlite3_bind_int(stmt, 8, httpOnly[i]);
          sqlite3_bind_int64(stmt, 9, nowUs + i);
          sqlite3_bind_int(stmt, 10, hasExpires[i]);
          sqlite3_bind_int(stmt, 11, isPersistent[i]);
          sqlite3_bind_int(stmt, 12, sameSite[i]);
          sqlite3_bind_int64(stmt, 13, nowUs + i);
          if (sqlite3_step(stmt) != 101) throw new InvalidOperationException("insert failed");
        } finally { sqlite3_finalize(stmt); }
      }
      if (sqlite3_exec(db, Utf8("COMMIT;"), IntPtr.Zero, IntPtr.Zero, out err) != 0) throw new InvalidOperationException("commit failed");
    } finally { sqlite3_close(db); }
  }
}
'@ -ReferencedAssemblies ([Security.Cryptography.ProtectedData].Assembly.Location)
}

function Get-MasterKey {
  param([Parameter(Mandatory = $true)][string]$Dir)
  $statePath = Join-Path $Dir 'Local State'
  if (-not [IO.File]::Exists($statePath)) { throw 'Local State is missing.' }
  $state = [IO.File]::ReadAllText($statePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
  $b64 = [string]$state.os_crypt.encrypted_key
  if (-not $b64) { throw 'Local State has no cookie key.' }
  $raw = [Convert]::FromBase64String($b64)
  if ($raw.Length -lt 6 -or [Text.Encoding]::ASCII.GetString($raw, 0, 5) -ne 'DPAPI') { throw 'Unexpected cookie key format.' }
  $blob = New-Object byte[] ($raw.Length - 5)
  [Array]::Copy($raw, 5, $blob, 0, $blob.Length)
  return [SwitcherNative]::Unprotect($blob)
}

# --- cookie encryption scheme -----------------------------------------------
# Chromium seals cookie values with one of two keys: the DPAPI
# `os_crypt.encrypted_key` (scheme v10) or the app-bound
# `app_bound_encrypted_key` (scheme v20, Chrome 127+). A v20 value decrypted
# with the DPAPI key is garbage, which is why a store with an app-bound key used
# to fail wholesale once Chromium migrated it.
#
# The app-bound blob is 'APPB' + 4 flag bytes + a protected key. Flag bit 0 says
# the user-DPAPI path is available (the key is a plain DPAPI blob); otherwise the
# key is system-protected and only the browser's elevation service can open it.
# The service is looked up by ProgID and may be missing (a portable app, a test
# session, an old install), so every step is behind a capability probe and a
# failure falls back to v10 with the reason logged.
#
# The decision is logged for every store: a store that cannot decrypt and a
# store that is simply signed out used to look identical.
function Get-AppBoundKey {
  param([Parameter(Mandatory = $true)][string]$Dir)
  $statePath = Join-Path $Dir 'Local State'
  $state = [IO.File]::ReadAllText($statePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
  $b64 = [string]$state.app_bound_encrypted_key
  if (-not $b64) { throw 'Local State has no app-bound key.' }
  $raw = [Convert]::FromBase64String($b64)
  if ($raw.Length -lt 9 -or [Text.Encoding]::ASCII.GetString($raw, 0, 4) -ne 'APPB') { throw 'Unexpected app-bound key format.' }
  $flags = [int]$raw[4]
  $payload = New-Object byte[] ($raw.Length - 8)
  [Array]::Copy($raw, 8, $payload, 0, $payload.Length)
  # A test seam: CF_TEST_APPBOUND forces the capability answer without a service.
  $forced = [string]$env:CF_TEST_APPBOUND
  if ($forced -eq 'on') { $flags = $flags -bor 1 }
  if ($forced -eq 'off') { $flags = $flags -band (-2) }

  $userDpapi = ($flags -band 1) -ne 0
  $comError = ''
  if ($userDpapi) {
    try { return [SwitcherNative]::Unprotect($payload) } catch { $comError = $_.Exception.Message }
  }
  # Path 2: only the elevation service holds the key material. Its DecryptData
  # takes the base64 ciphertext and returns the base64 key.
  $elevator = $null
  foreach ($progId in @('ChromeElevator.ElevatorService', 'ChromeElevator.ElevatorService.1')) {
    try { $elevator = New-Object -ComObject $progId -ErrorAction Stop; break } catch { }
  }
  if (-not $elevator) {
    if ($comError) { throw ('app-bound key did not open with DPAPI (' + $comError + ') and the elevation service is not registered.') }
    throw 'app-bound key is system-protected and the elevation service is not registered.'
  }
  try {
    $reply = $elevator.DecryptData([Convert]::ToBase64String($payload))
  } finally {
    try { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($elevator) } catch { }
  }
  if ($reply -is [byte[]]) { return [byte[]]$reply }
  $text = [string]$reply
  if (-not $text) { throw 'the elevation service returned no key.' }
  return [Convert]::FromBase64String($text)
}

# Which key this store's cookies are sealed with, plus both keys where the
# store can supply them. Warns and falls back to v10 instead of failing on a
# store whose app-bound key cannot be unwrapped in this session.
function Get-CookieKeySet {
  param([Parameter(Mandatory = $true)][string]$Dir)
  $statePath = Join-Path $Dir 'Local State'
  if (-not [IO.File]::Exists($statePath)) { throw 'Local State is missing.' }
  $state = [IO.File]::ReadAllText($statePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
  $hasAppBound = [bool]$state.app_bound_encrypted_key
  $keyV10 = $null
  $keyV20 = $null
  if ($state.os_crypt.encrypted_key) {
    try { $keyV10 = Get-MasterKey -Dir $Dir } catch { Write-CookieLog ('DPAPI cookie key unusable: ' + $_.Exception.Message) }
  }
  $reason = ''
  if ($hasAppBound) {
    try { $keyV20 = Get-AppBoundKey -Dir $Dir } catch { $reason = $_.Exception.Message }
  }
  $scheme = 'v10'
  if ($keyV20) {
    $scheme = 'v20'
    Write-CookieLog 'cookie scheme: v20 (app-bound key)'
  } elseif ($hasAppBound) {
    Write-CookieLog ('cookie scheme: v10 (app-bound key present but unusable: ' + $reason + ')')
  } else {
    Write-CookieLog 'cookie scheme: v10 (no app-bound key)'
  }
  if (-not $keyV10 -and -not $keyV20) { throw 'Local State has no usable cookie key.' }
  return [pscustomobject]@{ Scheme = $scheme; V10 = $keyV10; V20 = $keyV20 }
}

# --- owning process discovery ------------------------------------------------
# A locked store belongs to exactly one Claude instance. Stopping every Claude
# window is both rude and wrong: slot windows are separate profiles that must
# survive. These helpers stay pure so tools/app-owner-test.ps1 can exercise the
# matching rules without starting a real Claude.

function Get-ClaudeProcessRecords {
  return @(Get-CimInstance Win32_Process -Filter "Name = 'claude.exe' OR Name = 'Claude.exe'" -ErrorAction SilentlyContinue)
}

function Get-ClaudeArgumentString {
  param([string]$CommandLine)
  $text = ([string]$CommandLine).Trim()
  if (-not $text) { return '' }
  # The first token is the executable (quoted or not); the rest are its args.
  if ($text.StartsWith('"')) {
    $end = $text.IndexOf('"', 1)
    if ($end -gt 0) { return $text.Substring($end + 1).Trim() }
  }
  $space = $text.IndexOf(' ')
  if ($space -gt 0) { return $text.Substring($space + 1).Trim() }
  return ''
}

function Get-ClaudeRestartPath {
  param([string]$Path)
  $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\claude-desktop.exe'
  # The package install path is not directly launchable; the execution alias is.
  if ($Path -and ($Path -notmatch '(?i)\\WindowsApps\\Claude_[^\\]+\\')) { return $Path }
  if ([IO.File]::Exists($alias)) { return $alias }
  return $Path
}

# Returns the Claude processes that own $ProfileDir: a slot window carries
# --user-data-dir=<profile>, while the live/default instance is launched without
# that flag and only its helper processes mention the profile's data directory.
# The instance main is found by walking up from a matching process, then its
# whole subtree is selected; unrelated slot windows are left alone.
function Get-ProfileOwnerPlan {
  param(
    [object[]]$Processes = @(),
    [Parameter(Mandatory = $true)][string]$ProfileDir
  )
  $full = [IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
  $all = @($Processes | Where-Object { $_ })
  $byId = @{}
  foreach ($process in $all) {
    $id = [int]$process.ProcessId
    if ($id) { $byId[$id] = $process }
  }

  $direct = @($all | Where-Object {
    $line = [string]$_.CommandLine
    $line -and $line.IndexOf($full, [StringComparison]::OrdinalIgnoreCase) -ge 0
  })
  $exact = $direct.Count -gt 0
  $roots = @{}
  if ($exact) {
    foreach ($process in $direct) {
      $root = $process
      $guard = 0
      while ($guard -lt 32 -and $root.ParentProcessId -and $byId.ContainsKey([int]$root.ParentProcessId)) {
        $parent = $byId[[int]$root.ParentProcessId]
        if (([string]$parent.Name) -notmatch '(?i)^claude\.exe$') { break }
        $root = $parent
        $guard++
      }
      $roots[[int]$root.ProcessId] = $root
    }
  } else {
    # Also covers the fallback where the helper command lines carry the path in
    # another form: the default instance is the Claude main without a profile
    # flag. Slot windows always pass --user-data-dir and are skipped.
    foreach ($process in $all) {
      $line = [string]$process.CommandLine
      if ($line -match '(?i)--user-data-dir') { continue }
      if ($line -match '(?i)--type=') { continue }
      $roots[[int]$process.ProcessId] = $process
    }
  }

  $stop = @{}
  $queue = New-Object System.Collections.ArrayList
  foreach ($id in $roots.Keys) { $stop[$id] = $true; [void]$queue.Add($byId[$id]) }
  while ($queue.Count -gt 0) {
    $node = $queue[0]
    $queue.RemoveAt(0)
    foreach ($process in $all) {
      if ($stop.ContainsKey([int]$process.ProcessId)) { continue }
      if ($process.ParentProcessId -and [int]$process.ParentProcessId -eq [int]$node.ProcessId) {
        $stop[[int]$process.ProcessId] = $true
        [void]$queue.Add($process)
      }
    }
  }

  $restart = @()
  foreach ($id in ($roots.Keys | Sort-Object)) {
    $process = $byId[$id]
    $restart += [pscustomobject]@{
      ProcessId = [int]$id
      Path = [string]$process.ExecutablePath
      RestartPath = (Get-ClaudeRestartPath -Path ([string]$process.ExecutablePath))
      Arguments = (Get-ClaudeArgumentString -CommandLine ([string]$process.CommandLine))
    }
  }
  return [pscustomobject]@{
    Profile = $full
    Exact = $exact
    ProcessIds = @($stop.Keys | Sort-Object)
    Roots = $restart
  }
}

# Relaunches one stopped instance with the arguments it had before the stop.
# Every fallback is tried in turn; when all of them fail the donor stays closed,
# so the failure is logged instead of disappearing in the empty catch blocks.
function Restart-ClaudeProcess {
  param([object]$Root)
  if (-not $Root) { return }
  $arguments = [string]$Root.Arguments
  $path = [string]$Root.RestartPath
  if ($path) {
    try {
      if ($arguments) { Start-Process -FilePath $path -ArgumentList $arguments | Out-Null }
      else { Start-Process -FilePath $path | Out-Null }
      return
    } catch { }
  }
  $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\claude-desktop.exe'
  if ([IO.File]::Exists($alias)) {
    try {
      if ($arguments) { Start-Process -FilePath $alias -ArgumentList $arguments | Out-Null }
      else { Start-Process -FilePath $alias | Out-Null }
      return
    } catch { }
  }
  try {
    $pkg = Get-AppxPackage -Name '*Claude*' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pkg) {
      Start-Process explorer.exe -ArgumentList ('shell:AppsFolder\' + $pkg.PackageFamilyName + '!Claude') | Out-Null
      return
    }
    Write-CookieLog ('could not relaunch Claude (pid ' + [int]$Root.ProcessId + ', path ' + $path + ')')
  } catch {
    Write-CookieLog ('could not relaunch Claude (pid ' + [int]$Root.ProcessId + '): ' + $_.Exception.Message)
  }
}

# A database is not one file: a hot `-journal` (rollback mode) or a `-wal`/`-shm`
# pair (WAL mode) carries committed pages that the main file does not hold yet.
# Opening a copy without them reads the last checkpointed state or a torn one.
$script:DatabaseSidecarSuffixes = @('-wal', '-shm', '-journal')

# One file out of a possibly live profile. The share-read attempt is the fast
# path; a plain copy is the fallback when the writer holds the file exclusively.
function Copy-DatabaseFile {
  param([string]$Source, [string]$Target)
  try {
    $stream = [IO.File]::Open($Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      $out = [IO.File]::Create($Target)
      try { $stream.CopyTo($out) } finally { $out.Dispose() }
    } finally { $stream.Dispose() }
    return
  } catch { }
  [IO.File]::Copy($Source, $Target, $true)
}

# Every sidecar that exists next to the source. A sidecar that cannot be copied
# must not be swallowed: a main file without its journal is exactly the torn read
# this is here to prevent, so the caller's next attempt (with a close) takes over.
function Copy-DatabaseSidecars {
  param([string]$Source, [string]$Target)
  foreach ($suffix in $script:DatabaseSidecarSuffixes) {
    $from = $Source + $suffix
    if (-not [IO.File]::Exists($from)) { continue }
    Copy-DatabaseFile -Source $from -Target ($Target + $suffix)
  }
}

# Removes a temp copy with its sidecars so nothing is left behind in %TEMP%.
function Remove-DatabaseFile {
  param([string]$Path)
  foreach ($suffix in (@('') + $script:DatabaseSidecarSuffixes)) {
    Remove-Item -LiteralPath ($Path + $suffix) -Force -ErrorAction SilentlyContinue
  }
}

# A running browser or Claude keeps the database open; a plain copy fails. Open
# it with share-read-write and stream it out instead, with its journal.
function Copy-DatabaseShared {
  param([string]$Source, [string]$Target)
  Copy-DatabaseFile -Source $Source -Target $Target
  Copy-DatabaseSidecars -Source $Source -Target $Target
}

# Copies a cookie database out of a possibly live profile.
#
# Claude's Chromium opens Network\Cookies *without* share-read, so the shared
# read can never succeed while the app runs. A short ladder (3 tries, 200 ms)
# absorbs a momentary holder; only a store that stays held reaches the close.
#   -AllowClose  the close below is the guaranteed path and is entered straight
#                away when the probe fails
#   -NoClose     the probe is the whole attempt (a windowed profile must not be
#                closed just to look for a rotated cookie)
#   neither      no close available: two short retries for a transient lock
function Copy-Database {
  param([string]$Source, [string]$Target, [switch]$AllowClose, [switch]$NoClose)
  $script:DatabaseProbeCount++
  $probeError = $null
  try {
    Copy-DatabaseShared -Source $Source -Target $Target
    return
  } catch { $probeError = $_ }

  if ($AllowClose) {
    # BURN-01: one probe is not a verdict. A second grader, an antivirus or a
    # rotate-in-flight can hold the store for a moment, and a kill/restart cycle
    # is the expensive way to find out. Ladder first, close only when it stays
    # held.
    for ($ladder = 0; $ladder -lt 3; $ladder++) {
      Start-Sleep -Milliseconds 200
      $script:DatabaseProbeCount++
      try { Copy-DatabaseShared -Source $Source -Target $Target; return } catch { $probeError = $_ }
    }
    Write-CookieLog ('cookie store is held with no share-read, closing its owner: ' + $Source)
    # Stop only the instance that owns this store: its helpers point at the
    # profile directory while the live default instance's main process has no
    # --user-data-dir. Unrelated slot windows stay open.
    # The store is at <profile>\Network\Cookies, or at <profile>\Cookies in the
    # legacy layout. Only a literal Network level belongs to the store, so only
    # that one is stripped; two blind levels stripped a folder too many for the
    # legacy store and the owner plan then matched nothing.
    $dbDir = Split-Path $Source -Parent
    if ((Split-Path $dbDir -Leaf) -eq 'Network') { $profileDir = Split-Path $dbDir -Parent }
    else { $profileDir = $dbDir }
    $plan = Get-ProfileOwnerPlan -Processes (Get-ClaudeProcessRecords) -ProfileDir $profileDir
    $stopped = @()
    foreach ($id in $plan.ProcessIds) {
      try { Stop-Process -Id $id -Force -ErrorAction Stop; $stopped += $id } catch { }
    }
    foreach ($root in $plan.Roots) {
      try { Wait-Process -Id $root.ProcessId -Timeout 8 -ErrorAction SilentlyContinue } catch { }
    }
    if ($stopped.Count) { Start-Sleep -Milliseconds 500 }
    $copied = $false
    # BURN-02: the reopen belongs in a finally, and it must key on what was
    # actually killed ($stopped), not on $plan.Roots. A root the plan lists but
    # that was not running (or a donor who had already quit) used to be started
    # anyway, and a throw in this block left the owner closed for good.
    try {
      for ($attempt = 0; $attempt -lt 3 -and -not $copied; $attempt++) {
        try { Copy-DatabaseShared -Source $Source -Target $Target; $copied = $true } catch { Start-Sleep -Milliseconds 500 }
      }
      if (-not $copied) { Copy-DatabaseShared -Source $Source -Target $Target }
    } finally {
      # Reopen exactly what was closed, with the arguments it was started with.
      $restart = @($plan.Roots | Where-Object { $stopped -contains $_.ProcessId })
      foreach ($root in $restart) {
        try { Restart-ClaudeProcess -Root $root } catch { Write-CookieLog ('reopen failed for pid ' + $root.ProcessId + ': ' + $_.Exception.Message) }
      }
    }
    return
  }

  if (-not $NoClose) {
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
      Start-Sleep -Milliseconds 250
      try {
        Copy-DatabaseShared -Source $Source -Target $Target
        return
      } catch { $probeError = $_ }
    }
  }
  throw $probeError
}

# Only the real Claude hosts count. The old LIKE also matched lookalikes such
# as notclaude.ai or claude.ai.attacker.test, and a lookalike row could supply
# a fake sessionKey. The canonical domain cookie (.claude.ai) outranks a
# host-only claude.ai row when both carry the same name; lookalikes rank 0 and
# are dropped defensively even if a store ever slips one past the SQL filter.
function Get-ClaudeCookieHostRank {
  param([string]$HostKey)
  $hostName = ([string]$HostKey).Trim().ToLowerInvariant()
  if ($hostName -eq '.claude.ai') { return 2 }
  if ($hostName -eq 'claude.ai') { return 1 }
  return 0
}

function Get-ProfileCookies {
  param(
    [Parameter(Mandatory = $true)][string]$Dir,
    [string[]]$Names = $script:CookieNames,
    # Explicit keys skip the probe; otherwise the store's scheme decides which
    # keys are used and the decision is logged.
    # `Local State` lives in the browser ROOT, not in the profile directory, so a
    # caller that already probed the root must pass its keys in - a second probe
    # here would look for `Local State` one level too low and throw. An AppKey of
    # $null is a legitimate v10 answer, not "probe again".
    [object]$MasterKey = $null,
    [object]$AppKey = $null,
    [switch]$AllowClose,
    [switch]$NoClose
  )
  if ($null -eq $MasterKey) {
    $keys = Get-CookieKeySet -Dir $Dir
    $MasterKey = $keys.V10
    $AppKey = $keys.V20
  }
  $db = @('Network\Cookies', 'Cookies') | ForEach-Object { Join-Path $Dir $_ } | Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1
  if (-not $db) { throw 'Cookie database is missing.' }
  $temp = Join-Path $env:TEMP ('switcher-' + [guid]::NewGuid().ToString('N') + '.db')
  Copy-Database -Source $db -Target $temp -AllowClose:$AllowClose -NoClose:$NoClose
  try {
    $rows = [SwitcherNative]::ReadCookies($temp)
    # The allowlisted rows the store holds, before any decryption. A read that
    # loses rows used to look exactly like a store with fewer cookies; the count
    # makes it visible in the log.
    $stored = @($rows | Where-Object { Test-ClaudeCookieName -Name $_[1] -Names $Names }).Count
  } finally {
    Remove-DatabaseFile -Path $temp
  }

  # Exactly one row per cookie name survives. A higher-ranked host replaces an
  # earlier candidate; equal ranks keep the first row. Order follows the first
  # usable sighting so the payload stays stable between runs.
  $cookies = New-Object System.Collections.ArrayList
  $order = New-Object System.Collections.ArrayList
  $best = @{}
  $bestRank = @{}
  $considered = 0
  $failed = 0
  foreach ($row in $rows) {
    $hostKey = $row[0]; $name = $row[1]
    if (-not (Test-ClaudeCookieName -Name $name -Names $Names)) { continue }
    $rank = Get-ClaudeCookieHostRank -HostKey $hostKey
    if ($rank -le 0) { continue }
    if ($best.ContainsKey($name) -and $rank -le [int]$bestRank[$name]) { continue }
    $considered++
    # Keep the stored expiry flag and SameSite: a session row has no expiry
    # (expires_utc 0) and a Strict/binding row must not read back as Lax.
    $hasExpires = ([int]$row[9]) -ne 0
    $expiresUs = [long]$row[3]
    if (-not $hasExpires) { $expiresUs = 0 }
    $expires = 0
    if ($expiresUs -gt 1) { $expires = [long]([math]::Floor($expiresUs / 1000000) - 11644473600) }
    try {
      if ($row[6]) {
        $value = [SwitcherNative]::DecryptCookie([Convert]::FromBase64String($row[6]), $MasterKey, $AppKey, $hostKey)
      } else {
        $value = [string]$row[7]
      }
    } catch { $failed++; continue }
    if (-not $value) { $failed++; continue }
    if (-not $order.Contains($name)) { [void]$order.Add($name) }
    $best[$name] = [pscustomobject]@{
      domain = $hostKey
      hostOnly = -not $hostKey.StartsWith('.')
      path = $(if ($row[2]) { [string]$row[2] } else { '/' })
      secure = [bool]([int]$row[4])
      httpOnly = [bool]([int]$row[5])
      expirationDate = $expires
      hasExpires = $hasExpires
      isPersistent = ([int]$row[10]) -ne 0
      sameSite = [int]$row[8]
      expiresUtc = $expiresUs
      name = $name
      value = $value
    }
    $bestRank[$name] = $rank
  }
  foreach ($name in $order) {
    if ($best.ContainsKey($name)) { [void]$cookies.Add($best[$name]) }
  }
  # A partial read is not an empty one: name the row counts side by side so a
  # half-unreadable store (a rotated key mid-migration, a torn row) shows up
  # instead of quietly losing cookies.
  if ($failed -gt 0 -and $stored -gt 0) {
    Write-CookieLog ('partial cookie read: ' + $failed + ' of ' + $stored + ' row(s) did not decrypt (' + $Dir + ')')
  }
  # Every candidate row failing is not a signed-out profile: it is a wrong or
  # rotated master key, an app-bound v20 store, a different Windows user or a
  # truncated Local State. Returning an empty list made the caller say "no
  # session yet", so a total failure is raised (and logged) instead. A store
  # that is genuinely empty, or where only some rows fail, still returns a list.
  if ($considered -gt 0 -and $failed -eq $considered) {
    Write-CookieLog ('cookie store could not be decrypted: ' + $failed + ' of ' + $considered + ' row(s) failed (' + $Dir + ')')
    throw ('Cookie store could not be decrypted (' + $failed + ' of ' + $considered + ' rows).')
  }
  return $cookies
}

# Returns the session cookie exactly as the profile stored it: a V3-only session
# keeps name sessionKeyV3 and its host, so the seed copy can be verified against
# the same name/host instead of a renamed default.
#
# Chosen by rank, not by name order: a stale `sessionKey` row keeps its name
# forever, so trying that name first let an expired value shadow the live
# `sessionKeyV3` sitting next to it. The rank is (has a non-zero expiry, then the
# highest expiry); an exact tie prefers the newer V3 name.
function Get-SessionCookie {
  param([object[]]$Cookies)
  $best = $null
  $bestRank = -1
  $bestExpiry = 0
  $bestV3 = 0
  foreach ($cookie in @($Cookies)) {
    if (-not $cookie) { continue }
    $name = [string]$cookie.name
    $isV3 = 0
    if ($name -eq 'sessionKeyV3') { $isV3 = 1 }
    elseif ($name -ne 'sessionKey') { continue }
    $expiresUtc = 0
    if ($null -ne $cookie.expiresUtc) { $expiresUtc = [long]$cookie.expiresUtc }
    if ($expiresUtc -le 1) { $expiresUtc = 0 }
    $rank = 0
    if ($expiresUtc -gt 0 -and $cookie.hasExpires -ne $false) { $rank = 1 }
    $take = $false
    if (-not $best) { $take = $true }
    elseif ($rank -gt $bestRank) { $take = $true }
    elseif ($rank -eq $bestRank -and $expiresUtc -gt $bestExpiry) { $take = $true }
    elseif ($rank -eq $bestRank -and $expiresUtc -eq $bestExpiry -and $isV3 -gt $bestV3) { $take = $true }
    if ($take) {
      $best = $cookie
      $bestRank = $rank
      $bestExpiry = $expiresUtc
      $bestV3 = $isV3
    }
  }
  return $best
}

# Chromium stores SameSite as an integer: -1 unspecified, 0 None/no-restriction,
# 1 Lax, 2 Strict. Accept those numbers or the usual export names; a missing
# value keeps the historic Lax default so old cookie payloads stay unchanged.
function ConvertTo-CookieSameSite {
  param(
    [object]$Value = $null,
    [int]$Default = 1
  )
  if ($null -eq $Value) { return $Default }
  if ($Value -is [string]) {
    switch ($Value.Trim().ToLowerInvariant()) {
      'none' { return 0 }
      'no_restriction' { return 0 }
      'lax' { return 1 }
      'strict' { return 2 }
      'unspecified' { return -1 }
    }
  }
  $number = 0
  if ([int]::TryParse([string]$Value, [ref]$number) -and $number -ge -1 -and $number -le 2) {
    return $number
  }
  return $Default
}

# Normalizes one cookie object into the four per-row columns the native writer
# binds: expiry microseconds, has_expires, is_persistent and SameSite. A row
# without a usable expiry is a session cookie (expires_utc 0, flags 0).
function Get-CookieWritePlan {
  param([Parameter(Mandatory = $true)][object]$Cookie)
  $expirationDate = 0
  if ($null -ne $Cookie.expirationDate) { $expirationDate = [long]$Cookie.expirationDate }
  $expiresUs = 0
  if ($null -ne $Cookie.expiresUtc) { $expiresUs = [long]$Cookie.expiresUtc }
  if ($expiresUs -le 1) { $expiresUs = 0 }
  $hasExpires = $expirationDate -gt 0
  if ($null -ne $Cookie.hasExpires) { $hasExpires = ([bool]$Cookie.hasExpires) -and ($expirationDate -gt 0) }
  if (-not $hasExpires) {
    $expiresUs = 0
  } elseif ($expiresUs -eq 0) {
    $expiresUs = [long]($expirationDate * 1000000 + 11644473600000000)
  }
  $isPersistent = $hasExpires
  if ($null -ne $Cookie.isPersistent) { $isPersistent = ([bool]$Cookie.isPersistent) -and $hasExpires }
  return [pscustomobject]@{
    expiresUs = $expiresUs
    hasExpires = $hasExpires
    isPersistent = $isPersistent
    sameSite = (ConvertTo-CookieSameSite -Value $Cookie.sameSite)
    expirationDate = $(if ($hasExpires) { [long]([math]::Floor($expiresUs / 1000000) - 11644473600) } else { 0 })
  }
}

function Write-SeedCookies {
  param(
    [Parameter(Mandatory = $true)][string]$Dir,
    [Parameter(Mandatory = $true)][object[]]$Cookies
  )
  # Seed with the scheme this machine actually uses, and say which one: a v10
  # blob written into a store whose key is app-bound (or the other way round)
  # reads back as a decryption failure, not as a re-seedable mistake.
  $keys = Get-CookieKeySet -Dir $Dir
  $appBound = ($keys.Scheme -eq 'v20')
  if ($appBound) { $masterKey = $keys.V20 } else { $masterKey = $keys.V10 }
  Write-CookieLog ('seeding cookies as ' + $keys.Scheme + ' (' + $Dir + ')')
  $network = Join-Path $Dir 'Network'
  [IO.Directory]::CreateDirectory($network) | Out-Null
  $db = Join-Path $network 'Cookies'
  # Fresh file: let the writer create the table. A sidecar left from an earlier
  # store would be replayed into the new one, so all three go away together.
  Remove-DatabaseFile -Path $db

  $nowUs = [long]([DateTime]::UtcNow.ToFileTimeUtc() / 10)
  $domains = New-Object System.Collections.Generic.List[string]
  $names = New-Object System.Collections.Generic.List[string]
  $paths = New-Object System.Collections.Generic.List[string]
  $blobs = New-Object System.Collections.Generic.List[byte[]]
  $secure = New-Object System.Collections.Generic.List[int]
  $httpOnly = New-Object System.Collections.Generic.List[int]
  $sameSite = New-Object System.Collections.Generic.List[int]
  $expiresUs = New-Object System.Collections.Generic.List[long]
  $hasExpires = New-Object System.Collections.Generic.List[int]
  $isPersistent = New-Object System.Collections.Generic.List[int]

  foreach ($cookie in $Cookies) {
    $domain = [string]$cookie.domain
    if ($domain -notmatch 'claude\.ai') { continue }
    # Keep the original host form: a leading dot is a domain cookie, no dot is
    # host-only, and __Host-* names require the host-only form.
    $domain = $domain.ToLowerInvariant()
    # A `__Host-` name is a browser contract, not a label: Secure, Path=/ and no
    # Domain attribute. A row that breaks it is refused by Chromium on load (or
    # silently becomes a different cookie), so it must not be written.
    $cookieName = [string]$cookie.name
    if ($cookieName.StartsWith('__Host-')) {
      if (-not $cookie.secure) { throw ('The __Host- cookie ' + $cookieName + ' must be Secure.') }
      if ([string]$cookie.path -and ([string]$cookie.path) -ne '/') { throw ('The __Host- cookie ' + $cookieName + ' must have Path=/.') }
      if ($domain.StartsWith('.')) { throw ('The __Host- cookie ' + $cookieName + ' must be host-only, not ' + $domain + '.') }
    }
    # Every column is per row: one persistent cookie must not lend its expiry to
    # a session cookie, and SameSite must not be flattened to Lax.
    $plan = Get-CookieWritePlan -Cookie $cookie
    $names.Add([string]$cookie.name)
    $domains.Add($domain)
    $paths.Add($(if ($cookie.path) { [string]$cookie.path } else { '/' }))
    $blobs.Add([SwitcherNative]::EncryptCookie($masterKey, $domain, [string]$cookie.value, $appBound))
    $secure.Add($(if ($cookie.secure) { 1 } else { 0 }))
    $httpOnly.Add($(if ($cookie.httpOnly) { 1 } else { 0 }))
    $sameSite.Add([int]$plan.sameSite)
    $expiresUs.Add([long]$plan.expiresUs)
    $hasExpires.Add($(if ($plan.hasExpires) { 1 } else { 0 }))
    $isPersistent.Add($(if ($plan.isPersistent) { 1 } else { 0 }))
  }
  if ($names.Count -eq 0) { throw 'No claude.ai cookies to write.' }

  [SwitcherNative]::WriteCookies($db, $domains.ToArray(), $names.ToArray(), $paths.ToArray(), $blobs.ToArray(), $secure.ToArray(), $httpOnly.ToArray(), $sameSite.ToArray(), $expiresUs.ToArray(), $hasExpires.ToArray(), $isPersistent.ToArray(), $nowUs)

  $problem = [SwitcherNative]::SchemaProblem($db)
  if ($problem) { throw "Cookie table is missing columns: $problem" }

  # The row is written under its original name/host (sessionKeyV3 stays
  # sessionKeyV3 on .claude.ai), so verify exactly that row, not a renamed copy.
  # The expiry flags and SameSite are verified too, not only the decrypted value.
  # Every `__Host-` row is read back as well, not only the session: those are the
  # rows that carry the invariants above, and a lost one used to pass unnoticed.
  $verified = New-Object System.Collections.ArrayList
  $session = Get-SessionCookie -Cookies $Cookies
  if ($session) {
    $plan = Get-CookieWritePlan -Cookie $session
    $ok = Test-SeedCookie -Dir $Dir -Name $session.name -CookieHost $session.domain -Expected $session.value `
      -ExpectedSameSite $plan.sameSite -ExpectedHasExpires $plan.hasExpires `
      -ExpectedIsPersistent $plan.isPersistent -ExpectedExpirationDate $plan.expirationDate
    if (-not $ok) {
      throw ('The session cookie did not land under ' + $session.name + '@' + $session.domain + '.')
    }
    [void]$verified.Add([string]$session.name)
  }
  foreach ($cookie in @($Cookies)) {
    $cookieName = [string]$cookie.name
    if (-not $cookieName.StartsWith('__Host-') -or $verified.Contains($cookieName)) { continue }
    $plan = Get-CookieWritePlan -Cookie $cookie
    $ok = Test-SeedCookie -Dir $Dir -Name $cookieName -CookieHost ([string]$cookie.domain) -Expected ([string]$cookie.value) `
      -ExpectedSameSite $plan.sameSite -ExpectedHasExpires $plan.hasExpires `
      -ExpectedIsPersistent $plan.isPersistent -ExpectedExpirationDate $plan.expirationDate
    if (-not $ok) {
      throw ('The __Host- cookie ' + $cookieName + '@' + [string]$cookie.domain + ' did not land.')
    }
  }
  return $db
}

# Reads one seeded row back with the metadata the writer stored. Null means the
# row is absent, so callers can distinguish a missing cookie from a mismatch.
function Read-Cookie {
  param(
    [Parameter(Mandatory = $true)][string]$Dir,
    [string]$Name = 'sessionKey',
    [string]$CookieHost = ''
  )
  $keys = Get-CookieKeySet -Dir $Dir
  $db = Join-Path (Join-Path $Dir 'Network') 'Cookies'
  $row = [SwitcherNative]::ReadCookie($db, $Name, $keys.V10, $keys.V20, $CookieHost)
  if (-not $row) { return $null }
  $expiresUtc = [long]$row[5]
  $hasExpires = ([int]$row[3]) -ne 0
  $expirationDate = 0
  if ($hasExpires -and $expiresUtc -gt 1) { $expirationDate = [long]([math]::Floor($expiresUtc / 1000000) - 11644473600) }
  return [pscustomobject]@{
    host = [string]$row[0]
    value = [string]$row[1]
    sameSite = [int]$row[2]
    hasExpires = $hasExpires
    isPersistent = ([int]$row[4]) -ne 0
    expiresUtc = $expiresUtc
    expirationDate = $expirationDate
  }
}

# Verifies the seeded row under the exact name and host it was written with, so
# a V3-only session is not tested as a renamed sessionKey on another host. The
# optional expectations verify expiry and SameSite readback as well.
function Test-SeedCookie {
  param(
    [Parameter(Mandatory = $true)][string]$Dir,
    [string]$Name = 'sessionKey',
    [string]$CookieHost = '',
    [Parameter(Mandatory = $true)][string]$Expected,
    [object]$ExpectedSameSite = $null,
    [object]$ExpectedHasExpires = $null,
    [object]$ExpectedIsPersistent = $null,
    [object]$ExpectedExpirationDate = $null
  )
  $row = Read-Cookie -Dir $Dir -Name $Name -CookieHost $CookieHost
  if (-not $row) { return $false }
  if ($row.value -ne $Expected) { return $false }
  if ($null -ne $ExpectedSameSite -and $row.sameSite -ne (ConvertTo-CookieSameSite -Value $ExpectedSameSite)) { return $false }
  if ($null -ne $ExpectedHasExpires -and ([bool]$row.hasExpires) -ne [bool]$ExpectedHasExpires) { return $false }
  if ($null -ne $ExpectedIsPersistent -and ([bool]$row.isPersistent) -ne [bool]$ExpectedIsPersistent) { return $false }
  if ($null -ne $ExpectedExpirationDate -and $row.expirationDate -ne [long]$ExpectedExpirationDate) { return $false }
  return $true
}

# SIG # Begin signature block
# MIId6wYJKoZIhvcNAQcCoIId3DCCHdgCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCA+yPvUojEXFz2W
# f8zg88mSrfh34z3dES6snVUOawEb2aCCF5AwggRSMIICuqADAgECAhAQIHK8NpRC
# qU38grcQ2llhMA0GCSqGSIb3DQEBCwUAMEExCzAJBgNVBAYTAlVTMRgwFgYDVQQK
# DA9DbGF1ZGUgQWNjb3VudHMxGDAWBgNVBAMMD0NsYXVkZSBBY2NvdW50czAeFw0y
# NjExMTUxMTUyMjBaFw0yOTExMTUxMjAyMTlaMEExCzAJBgNVBAYTAlVTMRgwFgYD
# VQQKDA9DbGF1ZGUgQWNjb3VudHMxGDAWBgNVBAMMD0NsYXVkZSBBY2NvdW50czCC
# AaIwDQYJKoZIhvcNAQEBBQADggGPADCCAYoCggGBAM6IzixffQi9/xZGecZiH/Jw
# IaYQhgqgbt+WxUhDlOKtGdlGeogh5Gqt+U4OwAbJmUWC5I6A2CdC9Jy5Vk2t6Wz0
# GZd90c0RLRVKnDA0uaLuas0qOsKdwsjvh3e8nt3/nJ5r9qR6fiMOfrV4sMYIe5/X
# hpFmsupbJVR7q+h9tzdlonLvZwjhmEdwGHqIKXM8lAmn2k37tRlZHIia4wlHuEo7
# c5qBovNlFmwTIX0F5c0qfYGpo5g4tAoEa5sEnBwmibzv6xEwfoYzAFxtxmmvnwP0
# 7jYyHj3iys2bHkyLu6KgRA1TmI9+HtCXRhLFDgtdVnHI3fXei0bHwubxLZb25tzF
# m+UhNpr1sji6nhdn4ppdprxLYXkspTItCeD0yEiXOS3+4WPzfVv0vMiBNLAN5lPK
# +yttxOea3aTazhGI/L/Hcba6xQ/F1YHr0o4QC7OxLVkp+qexvP8voVjv0yzl+NXy
# hJ9enlnvjS9YNyoJkb+ODRbRTYbcSBKkg8VH4/680QIDAQABo0YwRDAOBgNVHQ8B
# Af8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwMwHQYDVR0OBBYEFIyaWIiWRvfj
# mQNrmWm4HyIuS0mxMA0GCSqGSIb3DQEBCwUAA4IBgQCPlLXsgYcc/gihiZiWcBBS
# 3ooEO5P+N/pucTP8iERQwvOzBox2Cy7bHye35WtoNpOTyyMJ8not3dIRvLWg/Xw5
# V4jCWW+FseI0m9sRB599Go0aJJfcz3GdCszdn1HwDNH1yAKWGoEQrl2Ysrxwh6Li
# PUG6gaSsKmHmdZf35MVPKw1KIbQ/gfEyQ0rKq27R4le7+PFSsIpFtoXQoLPlBc3T
# shlgmnW/8J1yyvVsBOj29G7UfTFVHj4ZMTFlzn8D8Qzbp538S56K1dIU34R+iw7M
# P7Rwf1AQshFguFrsBUA8N19PpIDQ0je9WhPUagtK9YB8PJLiStx896H3/zEYqAL6
# O5VgAffA5OUe2L/jPOCUBMgdpdYy4a/v260cjsFXsct8JCVmjw80I2sxHbtIzTe8
# ozEpwW67B3hY9MGnJWi8OrVK29yBIOQ8QyTadqX40883TN9qHZJx3/4rEo00XpvK
# SK8mBi8lxduedEfA6O8Gp9ergVFoXPMI1tWkmeFuxo4wggWNMIIEdaADAgECAhAO
# mxiO+dAt5+/bUOIIQBhaMA0GCSqGSIb3DQEBDAUAMGUxCzAJBgNVBAYTAlVTMRUw
# EwYDVQQKEwxEaWdpQ2VydCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20x
# JDAiBgNVBAMTG0RpZ2lDZXJ0IEFzc3VyZWQgSUQgUm9vdCBDQTAeFw0yMjA4MDEw
# MDAwMDBaFw0zMTExMDkyMzU5NTlaMGIxCzAJBgNVBAYTAlVTMRUwEwYDVQQKEwxE
# aWdpQ2VydCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20xITAfBgNVBAMT
# GERpZ2lDZXJ0IFRydXN0ZWQgUm9vdCBHNDCCAiIwDQYJKoZIhvcNAQEBBQADggIP
# ADCCAgoCggIBAL/mkHNo3rvkXUo8MCIwaTPswqclLskhPfKK2FnC4SmnPVirdprN
# rnsbhA3EMB/zG6Q4FutWxpdtHauyefLKEdLkX9YFPFIPUh/GnhWlfr6fqVcWWVVy
# r2iTcMKyunWZanMylNEQRBAu34LzB4TmdDttceItDBvuINXJIB1jKS3O7F5OyJP4
# IWGbNOsFxl7sWxq868nPzaw0QF+xembud8hIqGZXV59UWI4MK7dPpzDZVu7Ke13j
# rclPXuU15zHL2pNe3I6PgNq2kZhAkHnDeMe2scS1ahg4AxCN2NQ3pC4FfYj1gj4Q
# kXCrVYJBMtfbBHMqbpEBfCFM1LyuGwN1XXhm2ToxRJozQL8I11pJpMLmqaBn3aQn
# vKFPObURWBf3JFxGj2T3wWmIdph2PVldQnaHiZdpekjw4KISG2aadMreSx7nDmOu
# 5tTvkpI6nj3cAORFJYm2mkQZK37AlLTSYW3rM9nF30sEAMx9HJXDj/chsrIRt7t/
# 8tWMcCxBYKqxYxhElRp2Yn72gLD76GSmM9GJB+G9t+ZDpBi4pncB4Q+UDCEdslQp
# JYls5Q5SUUd0viastkF13nqsX40/ybzTQRESW+UQUOsxxcpyFiIJ33xMdT9j7CFf
# xCBRa2+xq4aLT8LWRV+dIPyhHsXAj6KxfgommfXkaS+YHS312amyHeUbAgMBAAGj
# ggE6MIIBNjAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQWBBTs1+OC0nFdZEzfLmc/
# 57qYrhwPTzAfBgNVHSMEGDAWgBRF66Kv9JLLgjEtUYunpyGd823IDzAOBgNVHQ8B
# Af8EBAMCAYYweQYIKwYBBQUHAQEEbTBrMCQGCCsGAQUFBzABhhhodHRwOi8vb2Nz
# cC5kaWdpY2VydC5jb20wQwYIKwYBBQUHMAKGN2h0dHA6Ly9jYWNlcnRzLmRpZ2lj
# ZXJ0LmNvbS9EaWdpQ2VydEFzc3VyZWRJRFJvb3RDQS5jcnQwRQYDVR0fBD4wPDA6
# oDigNoY0aHR0cDovL2NybDMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0QXNzdXJlZElE
# Um9vdENBLmNybDARBgNVHSAECjAIMAYGBFUdIAAwDQYJKoZIhvcNAQEMBQADggEB
# AHCgv0NcVec4X6CjdBs9thbX979XB72arKGHLOyFXqkauyL4hxppVCLtpIh3bb0a
# FPQTSnovLbc47/T/gLn4offyct4kvFIDyE7QKt76LVbP+fT3rDB6mouyXtTP0UNE
# m0Mh65ZyoUi0mcudT6cGAxN3J0TU53/oWajwvy8LpunyNDzs9wPHh6jSTEAZNUZq
# aVSwuKFWjuyk1T3osdz9HNj0d1pcVIxv76FQPfx2CWiEn2/K2yCNNWAcAgPLILCs
# WKAOQGPFmCLBsln1VWvPJ6tsds5vIy30fnFqI2si/xK4VC0nftg62fC2h5b9W9Fc
# rBjDTZ9ztwGpn1eqXijiuZQwgga0MIIEnKADAgECAhANx6xXBf8hmS5AQyIMOkmG
# MA0GCSqGSIb3DQEBCwUAMGIxCzAJBgNVBAYTAlVTMRUwEwYDVQQKEwxEaWdpQ2Vy
# dCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20xITAfBgNVBAMTGERpZ2lD
# ZXJ0IFRydXN0ZWQgUm9vdCBHNDAeFw0yNTA1MDcwMDAwMDBaFw0zODAxMTQyMzU5
# NTlaMGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8G
# A1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBT
# SEEyNTYgMjAyNSBDQTEwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQC0
# eDHTCphBcr48RsAcrHXbo0ZodLRRF51NrY0NlLWZloMsVO1DahGPNRcybEKq+Ruw
# OnPhof6pvF4uGjwjqNjfEvUi6wuim5bap+0lgloM2zX4kftn5B1IpYzTqpyFQ/4B
# t0mAxAHeHYNnQxqXmRinvuNgxVBdJkf77S2uPoCj7GH8BLuxBG5AvftBdsOECS1U
# kxBvMgEdgkFiDNYiOTx4OtiFcMSkqTtF2hfQz3zQSku2Ws3IfDReb6e3mmdglTca
# arps0wjUjsZvkgFkriK9tUKJm/s80FiocSk1VYLZlDwFt+cVFBURJg6zMUjZa/zb
# CclF83bRVFLeGkuAhHiGPMvSGmhgaTzVyhYn4p0+8y9oHRaQT/aofEnS5xLrfxnG
# pTXiUOeSLsJygoLPp66bkDX1ZlAeSpQl92QOMeRxykvq6gbylsXQskBBBnGy3tW/
# AMOMCZIVNSaz7BX8VtYGqLt9MmeOreGPRdtBx3yGOP+rx3rKWDEJlIqLXvJWnY0v
# 5ydPpOjL6s36czwzsucuoKs7Yk/ehb//Wx+5kMqIMRvUBDx6z1ev+7psNOdgJMoi
# wOrUG2ZdSoQbU2rMkpLiQ6bGRinZbI4OLu9BMIFm1UUl9VnePs6BaaeEWvjJSjNm
# 2qA+sdFUeEY0qVjPKOWug/G6X5uAiynM7Bu2ayBjUwIDAQABo4IBXTCCAVkwEgYD
# VR0TAQH/BAgwBgEB/wIBADAdBgNVHQ4EFgQU729TSunkBnx6yuKQVvYv1Ensy04w
# HwYDVR0jBBgwFoAU7NfjgtJxXWRM3y5nP+e6mK4cD08wDgYDVR0PAQH/BAQDAgGG
# MBMGA1UdJQQMMAoGCCsGAQUFBwMIMHcGCCsGAQUFBwEBBGswaTAkBggrBgEFBQcw
# AYYYaHR0cDovL29jc3AuZGlnaWNlcnQuY29tMEEGCCsGAQUFBzAChjVodHRwOi8v
# Y2FjZXJ0cy5kaWdpY2VydC5jb20vRGlnaUNlcnRUcnVzdGVkUm9vdEc0LmNydDBD
# BgNVHR8EPDA6MDigNqA0hjJodHRwOi8vY3JsMy5kaWdpY2VydC5jb20vRGlnaUNl
# cnRUcnVzdGVkUm9vdEc0LmNybDAgBgNVHSAEGTAXMAgGBmeBDAEEAjALBglghkgB
# hv1sBwEwDQYJKoZIhvcNAQELBQADggIBABfO+xaAHP4HPRF2cTC9vgvItTSmf83Q
# h8WIGjB/T8ObXAZz8OjuhUxjaaFdleMM0lBryPTQM2qEJPe36zwbSI/mS83afsl3
# YTj+IQhQE7jU/kXjjytJgnn0hvrV6hqWGd3rLAUt6vJy9lMDPjTLxLgXf9r5nWMQ
# wr8Myb9rEVKChHyfpzee5kH0F8HABBgr0UdqirZ7bowe9Vj2AIMD8liyrukZ2iA/
# wdG2th9y1IsA0QF8dTXqvcnTmpfeQh35k5zOCPmSNq1UH410ANVko43+Cdmu4y81
# hjajV/gxdEkMx1NKU4uHQcKfZxAvBAKqMVuqte69M9J6A47OvgRaPs+2ykgcGV00
# TYr2Lr3ty9qIijanrUR3anzEwlvzZiiyfTPjLbnFRsjsYg39OlV8cipDoq7+qNNj
# qFzeGxcytL5TTLL4ZaoBdqbhOhZ3ZRDUphPvSRmMThi0vw9vODRzW6AxnJll38F0
# cuJG7uEBYTptMSbhdhGQDpOXgpIUsWTjd6xpR6oaQf/DJbg3s6KCLPAlZ66RzIg9
# sC+NJpud/v4+7RWsWCiKi9EOLLHfMR2ZyJ/+xhCx9yHbxtl5TPau1j/1MIDpMPx0
# LckTetiSuEtQvLsNz3Qbp7wGWqbIiOWCnb5WqxL3/BAPvIXKUjPSxyZsq8WhbaM2
# tszWkPZPubdcMIIG7TCCBNWgAwIBAgIQCE/cM09+RU7bww+P+ZIYNTANBgkqhkiG
# 9w0BAQsFADBpMQswCQYDVQQGEwJVUzEXMBUGA1UEChMORGlnaUNlcnQsIEluYy4x
# QTA/BgNVBAMTOERpZ2lDZXJ0IFRydXN0ZWQgRzQgVGltZVN0YW1waW5nIFJTQTQw
# OTYgU0hBMjU2IDIwMjUgQ0ExMB4XDTI2MDgwNTAwMDAwMFoXDTM3MTEwNDIzNTk1
# OVowYzELMAkGA1UEBhMCVVMxFzAVBgNVBAoTDkRpZ2lDZXJ0LCBJbmMuMTswOQYD
# VQQDEzJEaWdpQ2VydCBTSEEyNTYgUlNBNDA5NiBUaW1lc3RhbXAgUmVzcG9uZGVy
# IDIwMjYgMTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBALZ7pvLJ/s1K
# +NSbTGWz/TjGMPh8CQ6RucZCLv5anHzWJjF/NWJrFIhy24fcpKXlgRiky4WAawDf
# U3YP0BMxt9l3Dm5oCG5Z69AqEN1kgHg2epx+l+lZBcmJCcN0ASURML5uFIS80sZs
# DwO3BSkUxDjLJhBI+qiZP3aixAC/qEGLjsBNlLol9VZ7pfGEXiMlneJIC5/YKuiz
# VzNFKZZEeoy/0B8Zm+nzKBgSWG52lCO1w+nCg6XpCtklTJXeIg283hw7TmmsZXR+
# SMbjbrEOvZ3fP2VxIgeR28Y90ZStd3F9VuA5RVynb/whITPAo9b75Zr4Ta6Mj3UR
# m26QZYMn/FnbuTegcoRcFEZ9FOqM5T6MTdtr/n74lIT/ug0eeOzmZ6QTFg33otX+
# bFRsIolvykE1jive4PuESaT8zzVeFWDAMDtozNgLctkGD1ZjkEyZtJrLl5ya0m5d
# oH/ScpaZCZVl6pNUOCybMc/kxC6EAmSJY24L0yYKD1Nkddsnb/ItVKi/2nXpQNMu
# 1PT5prW83vV8d67WowuUs0HdY4H8AMLGvdL/WHEj3ZnqMqAQQP9u3Ai9t+5eQ02G
# Dwy0ODjdzi0xlp70W+ow63/0++YDEX1M0iwgUHwbrJvfpklkZQvw3+kv3vUPItdw
# roczk9icflf55W1zOEKAcJVAIXpcMCU9AgMBAAGjggGVMIIBkTAMBgNVHRMBAf8E
# AjAAMB0GA1UdDgQWBBQUyWOKMC7USvtulPPm40B+9ezN4jAfBgNVHSMEGDAWgBTv
# b1NK6eQGfHrK4pBW9i/USezLTjAOBgNVHQ8BAf8EBAMCB4AwFgYDVR0lAQH/BAww
# CgYIKwYBBQUHAwgwgZUGCCsGAQUFBwEBBIGIMIGFMCQGCCsGAQUFBzABhhhodHRw
# Oi8vb2NzcC5kaWdpY2VydC5jb20wXQYIKwYBBQUHMAKGUWh0dHA6Ly9jYWNlcnRz
# LmRpZ2ljZXJ0LmNvbS9EaWdpQ2VydFRydXN0ZWRHNFRpbWVTdGFtcGluZ1JTQTQw
# OTZTSEEyNTYyMDI1Q0ExLmNydDBfBgNVHR8EWDBWMFSgUqBQhk5odHRwOi8vY3Js
# My5kaWdpY2VydC5jb20vRGlnaUNlcnRUcnVzdGVkRzRUaW1lU3RhbXBpbmdSU0E0
# MDk2U0hBMjU2MjAyNUNBMS5jcmwwIAYDVR0gBBkwFzAIBgZngQwBBAIwCwYJYIZI
# AYb9bAcBMA0GCSqGSIb3DQEBCwUAA4ICAQCNxTphHp1SCt+ZrAmAfn0oQLFr0mLy
# wSLaDXQIENoyKqxrFbJblzCVP/pkXmwXOdrOpWygLzlT12os5ipDCy35RBCg2UMe
# ApEtrfGhz45F4Wt4WGdNdIbRWt3YTYJmpR+b7lr4d7Uwn+H600u4D7RnOGf8Wj4U
# NgAdZkfHhHv1mx9EVh71SJelcEN/oORSjXzdjfw1iZH9d8Nh/thn6hH23d+VsPAr
# 6GAYyzSA02nXD1nYLI7Ijmiv+xLCiYC41DSFYL3GhTiy0PxpawPtGRyaBVGzq+Ui
# TfM8pD7KVyF5aQyWP4KhVGUUTnmm/RlYJoW3TiXA/+t0YcT2oRVBm3JETjajHug2
# AL+v5jhtKVnd3D0rbHXEu27o+Q8p4sEWPMqKDB+qbceb6T/6WcwTwXmQ9lOCLLYc
# sQeSWmvKqzpAec9etE14jOQAzLKWdE3w/TCaKtLRaRT7LCkRYVnhA2D73FLje1O5
# b3HR5eHs0NzU/+xX7NbEdcofy0W3Wdwd1XOqtlpg/JgwtKfZM5dqO94lbUveOiJB
# I+xZEbGRsMNbXmMREUTgu+Oca7Y73MPWcslIx2VhkSKSXjDbD6rgg39H5Mh7Qfie
# AIjWagkJNt68Yfim6cjEzVSiLSeZfdkr5dtFPTW6jATlWJdYeeDRGCyatf8R1hSj
# zSvdN8yWQPT9gzGCBbEwggWtAgEBMFUwQTELMAkGA1UEBhMCVVMxGDAWBgNVBAoM
# D0NsYXVkZSBBY2NvdW50czEYMBYGA1UEAwwPQ2xhdWRlIEFjY291bnRzAhAQIHK8
# NpRCqU38grcQ2llhMA0GCWCGSAFlAwQCAQUAoIGEMBgGCisGAQQBgjcCAQwxCjAI
# oAKAAKECgAAwGQYJKoZIhvcNAQkDMQwGCisGAQQBgjcCAQQwHAYKKwYBBAGCNwIB
# CzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIOx+g343Tm+YOOOw9hFA
# tJabW7ebiz/esCRlld42ReVFMA0GCSqGSIb3DQEBAQUABIIBgHpk0S4tfqQpTqo7
# gzMfp60GY3lwOeYcvyJ6DtID7eYwipBVAQDOs0//JQ83TKY21Egc1UFm3WBY5xNO
# aN35hLNWiDx82Q8sCVkSyswi1/YL3ARVZ9HasKL/kQFVCgQ1u3ufI1cjaY8gsirE
# FrY6el1meryKZ37Z0M4xMKoQ+hnyUGtr+4ysU5WWljGo0bgMhWhyfUAltvhZYNWm
# f+SshDEKbmMhoKpAeSMX03sESMH2jg+F9xUBbqq81CgFZS8KumSBowfCsKweUzNg
# KWHIWzm+26Nmfapl5H5FHYDF+KktU5NeFm+N7VLvzC+vbbJL4rrfgFwn9teWNDkN
# ngmK3wG2DW6lduR6aleDCF30lkFLcHCWRAyk3rHYbPShgkpLaYnaaCZFINLo80fx
# CfE1Ik7QsMKuM4AzZND22IzbbasGOHkSb2jDiEaFk1WepY0H6xEu+m2PJ76Xyfrn
# Q8rsMFiZFkDgNK6xnEyG+1CdMxjR1wCElBYuH3BviMf+cX12TqGCAyYwggMiBgkq
# hkiG9w0BCQYxggMTMIIDDwIBATB9MGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5E
# aWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1l
# U3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBDQTECEAhP3DNPfkVO28MPj/mS
# GDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkqhkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwG
# CSqGSIb3DQEJBTEPFw0yNjExMjkxNDI0NDRaMC8GCSqGSIb3DQEJBDEiBCCXp52Z
# Pa656zxJVAEu+zySKkoxA5bsY5Tr+OXe18dEmzANBgkqhkiG9w0BAQEFAASCAgBl
# 9IwWiqP3R1hZhu525lREdCqFOzYwWUhXwu3dwyzleHzn9RO2QI1C0/4adwTlqE7s
# bolt2aEKp7aNoHcJ3T2NyCxOGrrOgB+svHVNHIxTAKaGbusTc7AAai9beXQpyzOW
# VTr8IJzk5Jsoe32V+uw5YGASJKgQcKuAfGcewAsyihdavAv6tVTkoBnvy6iVgu2w
# R1jNpzzFjTQ2KysmitF0tacEOERHKYRzs/9RfiReAm/P+BMhzix6Rr1eX5skM7Mu
# 6BUdtKm569k/hfrI+7cxMjP11ZO5lFcnt7WbFYoYLj/RpFVvlg/6cu+rX79BvsIh
# J5w+NoOKeCHdC80P9YuH67gYQ7B+cR1IpEPpGta6ZlPZvbsjzBM5btdrF1c8pkxE
# ilJJb3q5i7TTEC1htl8rw5dlhj8SkY6Wp13M2GTFOU6mPN+5ST9kZ3j8TIxyC1WM
# qPUBHB0zMZB9+kGwi3sYaz4nQgpR5CChu+pPwOrO8X6LSJY5Zmg0aPaLwxjk78vz
# dSgLOIo7YPSn0504WTHUtxOpJPXaaFfuxjgVPAdIPtcMP/R49Ycfhd076NgrhJ3l
# QLMv+z3RT/O+aA1NL6g/mz4T6epNL6VWhsNPJfrkCYOK+fKGAzC/YANpTUj4wVSx
# 0cHhC1vbYJFVtXjO9Wym7hUyXMxn2SrUi+JtN+OLNg==
# SIG # End signature block
