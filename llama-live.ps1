# llama-live - live terminal dashboard for llama.cpp's llama-server, in a single PowerShell file.
# https://github.com/rudesssolo/llama-live   MIT License
#
# It only reads: the llama-server log, the process data, nvidia-smi and, if one is running, a hardware monitor for the CPU sensors.
# It never sends a request to llama-server, so it can stay open while you measure speed.
#   powershell -ExecutionPolicy Bypass -File .\llama-live.ps1
# Keys: Q or Esc quits (the server keeps running), T changes theme, C clears chart and peak, P pauses.
#
# Start llama-server with --log-file: without it the server is still detected, but requests and speed stay unknown.
# The dashboard waits for the server, attaches by itself when it starts and follows restarts, also of a server run as administrator.
#
# MODEL PLACEMENT is computed, because llama-server does not log it at the default verbosity: it comes from the command line of the
# server and from the headers of the GGUF files, with the same rule as llama.cpp (load_tensors in llama-model.cpp).
# 'context & other' is the rest of the VRAM in use according to nvidia-smi: context, compute buffers and other programs.
# Memory bandwidth is the theoretical bandwidth at the current clock, not the actual traffic.
# CPU temperature and power need a driver, so they are read from HWiNFO, LibreHardwareMonitor or MSI Afterburner, if one is running.
[CmdletBinding()]
param(
  [string]$LogFile = '',                  # llama-server log to follow; normally found from the command line of the server
  [string]$LogDir = $PSScriptRoot,        # folder searched for llama-server*.log when the command line cannot be read or no server is running
  [ValidateSet('Neon', 'Aurora', 'Ember', 'Matrix')][string]$Theme = 'Neon',
  [string]$ModelTheme = '',               # theme by model name, for example 'mistral=Ember,qwen=Aurora' (the names are regular expressions)
  [double]$Reference = 0,                 # reference speed in tok/s: SESSION shows how far the average is from it
  [string]$BenchDir = '',                 # folder with benchmark result files: shows the BENCHMARK panel (format in the README)
  [int]$SensorPort = 8085,                # port of the LibreHardwareMonitor web server
  [int]$RefreshMs = 500,
  [switch]$Once                           # draws one frame and exits
)
$ProgressPreference = 'SilentlyContinue'
$inv = [System.Globalization.CultureInfo]::InvariantCulture
$utf8 = New-Object System.Text.UTF8Encoding($false)
$e = [string][char]27
if ($RefreshMs -lt 200) { $RefreshMs = 200 }
if (-not $LogDir) { $LogDir = (Get-Location).Path }

# ---------------------------------------------------------------- characters and colours
$onWindows = ($env:OS -eq 'Windows_NT')
$full = [string][char]0x2588; $slimChar = [string][char]0x2586
$eighthsV = @(' ') + @(0x2581..0x2588 | ForEach-Object { [string][char]$_ })
$eighthsH = @(' ') + @(0x258F, 0x258E, 0x258D, 0x258C, 0x258B, 0x258A, 0x2589, 0x2588 | ForEach-Object { [string][char]$_ })
$dot = [string][char]0x25CF; $ring = [string][char]0x25CB; $mid = [string][char]0x00B7
$up = [string][char]0x25B2; $down = [string][char]0x25BC; $dash = [string][char]0x2500; $bar = [string][char]0x2502
$tl = [string][char]0x250C; $tr = [string][char]0x2510; $bl = [string][char]0x2514; $br = [string][char]0x2518
if ($env:WT_SESSION -or -not $onWindows) { $tl = [string][char]0x256D; $tr = [string][char]0x256E; $bl = [string][char]0x2570; $br = [string][char]0x256F }
$spin = @(0x280B, 0x2819, 0x2839, 0x2838, 0x283C, 0x2834, 0x2826, 0x2827, 0x2807, 0x280F | ForEach-Object { [string][char]$_ })
if ($onWindows -and -not $env:WT_SESSION) { $spin = @('|', '/', '-', '\') }

function Fg([int]$r, [int]$g, [int]$b) { return ($e + '[38;2;' + $r + ';' + $g + ';' + $b + 'm') }
function Bg([int]$r, [int]$g, [int]$b) { return ($e + '[48;2;' + $r + ';' + $g + ';' + $b + 'm') }

# 101 colours blended between the given stops (r, g, b triples in a row).
function Gradient([int[]]$stops) {
  $n = [int]($stops.Count / 3)
  $out = New-Object string[] 101
  for ($i = 0; $i -le 100; $i++) {
    $x = $i / 100.0 * ($n - 1)
    $k = [int][Math]::Floor($x); if ($k -ge $n - 1) { $k = $n - 2 }
    $f = $x - $k
    $c = @(0, 0, 0)
    for ($j = 0; $j -lt 3; $j++) { $c[$j] = [int]($stops[$k * 3 + $j] + ($stops[$k * 3 + 3 + $j] - $stops[$k * 3 + $j]) * $f) }
    $out[$i] = Fg $c[0] $c[1] $c[2]
  }
  return , $out
}

$themes = [ordered]@{
  Neon   = @{ Grad = @(0, 229, 255, 124, 92, 255, 255, 46, 151); Bg = @(11, 13, 26); Track = @(33, 37, 62); Line = @(58, 64, 104); Layer = @(28, 212, 255) }
  Aurora = @{ Grad = @(0, 255, 163, 0, 194, 255, 150, 100, 255); Bg = @(7, 17, 24); Track = @(24, 46, 58); Line = @(42, 78, 94); Layer = @(0, 194, 255) }
  Ember  = @{ Grad = @(255, 221, 87, 255, 120, 60, 226, 32, 92); Bg = @(22, 12, 13); Track = @(58, 34, 34); Line = @(100, 58, 54); Layer = @(255, 132, 58) }
  Matrix = @{ Grad = @(10, 120, 62, 30, 224, 110, 214, 255, 226); Bg = @(4, 14, 8); Track = @(16, 46, 28); Line = @(28, 82, 50); Layer = @(200, 255, 214) }
}
$script:themeName = $Theme
$heat = Gradient @(46, 213, 115, 255, 204, 64, 255, 71, 87)

function Set-Theme([string]$name) {
  $t = $themes[$name]
  $script:themeName = $name
  $script:G = Gradient $t.Grad
  $script:cBg = Bg $t.Bg[0] $t.Bg[1] $t.Bg[2]
  $script:cTrackBg = Bg $t.Track[0] $t.Track[1] $t.Track[2]
  $script:cLayer = Fg $t.Layer[0] $t.Layer[1] $t.Layer[2]
  $script:cGrid = Fg $t.Track[0] $t.Track[1] $t.Track[2]
  $script:cLine = Fg $t.Line[0] $t.Line[1] $t.Line[2]
}
Set-Theme $Theme
$cText = Fg 232 236 248; $cDim = Fg 138 146 176; $cWhite = Fg 255 255 255
$cGreen = Fg 46 213 115; $cAmber = Fg 255 190 70; $cRed = Fg 255 84 98; $cBlue = Fg 98 160 255; $cViolet = Fg 178 132 255
$bold = $e + '[1m'; $thin = $e + '[22m'

function Num($v, [string]$f) { return ([double]$v).ToString($f, $inv) }
function Clock([double]$s) {
  if ($s -lt 0) { $s = 0 }
  $t = [TimeSpan]::FromSeconds([Math]::Floor($s))
  if ($t.TotalHours -ge 1) { return ('{0}h {1:00}m' -f [int][Math]::Floor($t.TotalHours), $t.Minutes) }
  if ($t.TotalMinutes -ge 1) { return ('{0}m {1:00}s' -f $t.Minutes, $t.Seconds) }
  return ('{0}s' -f $t.Seconds)
}
function Short([string]$s, [int]$w) {
  if ($s.Length -le $w) { return $s }
  if ($w -lt 6) { return $s.Substring(0, [Math]::Max(0, $w)) }
  $a = [int][Math]::Floor(($w - 2) / 2); $b = $w - 2 - $a
  return ($s.Substring(0, $a) + '..' + $s.Substring($s.Length - $b))
}

# ---------------------------------------------------------------- building blocks
# A row exactly $w wide: pairs of style, text. If the style is a number, the text is already coloured and the number is its visible
# width. $right is aligned to the right.
function Line([int]$w, [object[]]$left, [object[]]$right) {
  $rw = 0; $rs = New-Object System.Text.StringBuilder
  if ($right) {
    for ($i = 0; $i -lt $right.Count; $i += 2) {
      if ($right[$i] -is [int]) { $rw += $right[$i]; [void]$rs.Append($right[$i + 1]) }
      else { $t = [string]$right[$i + 1]; $rw += $t.Length; [void]$rs.Append($right[$i]).Append($t) }
    }
    if ($rw -gt $w) { $rw = 0; [void]$rs.Clear() }
  }
  $room = $w - $rw; $n = 0
  $sb = New-Object System.Text.StringBuilder
  for ($i = 0; $i -lt $left.Count; $i += 2) {
    $a = $left[$i]
    if ($a -is [int]) { if ($n + $a -le $room) { [void]$sb.Append($left[$i + 1]); $n += $a } }
    else {
      $t = [string]$left[$i + 1]
      if ($t.Length -gt $room - $n) { $t = $t.Substring(0, [Math]::Max(0, $room - $n)) }
      [void]$sb.Append($a).Append($t); $n += $t.Length
    }
  }
  if ($n -lt $room) { [void]$sb.Append(' ' * ($room - $n)) }
  return $sb.Append($rs.ToString()).ToString()
}

# Full-height bar with a gradient, filled to an eighth of a character.
function Meter([double]$frac, [int]$w, [string[]]$lut) {
  if ($w -lt 1) { return '' }
  if ([double]::IsNaN($frac) -or $frac -lt 0) { $frac = 0 }
  if ($frac -gt 1) { $frac = 1 }
  $u = [int][Math]::Round($frac * $w * 8); $whole = [int][Math]::Floor($u / 8); $part = $u % 8
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append($script:cTrackBg)
  $div = [Math]::Max(1, $w - 1)
  for ($i = 0; $i -lt $whole; $i++) { [void]$sb.Append($lut[[int]($i * 100 / $div)]).Append($full) }
  $used = $whole
  if ($part -gt 0 -and $used -lt $w) { [void]$sb.Append($lut[[int]($used * 100 / $div)]).Append($eighthsH[$part]); $used++ }
  if ($used -lt $w) { [void]$sb.Append(' ' * ($w - $used)) }
  return $sb.Append($script:cBg).ToString()
}

# Slim bar (three quarters of a row), for bars stacked one below the other.
function Slim([double]$frac, [int]$w, [string[]]$lut) {
  if ($w -lt 1) { return '' }
  if ([double]::IsNaN($frac) -or $frac -lt 0) { $frac = 0 }
  if ($frac -gt 1) { $frac = 1 }
  $on = [int][Math]::Round($frac * $w); if ($frac -gt 0 -and $on -eq 0) { $on = 1 }
  $sb = New-Object System.Text.StringBuilder; $div = [Math]::Max(1, $w - 1)
  for ($i = 0; $i -lt $on; $i++) { [void]$sb.Append($lut[[int]($i * 100 / $div)]).Append($slimChar) }
  if ($on -lt $w) { [void]$sb.Append($script:cGrid).Append($slimChar * ($w - $on)) }
  return $sb.ToString()
}

function Panel([string]$title, [int]$w, [string[]]$rows, [string]$note, [string]$foot) {
  $out = New-Object string[] ($rows.Count + 2)
  $t = ' ' + $title + ' '; $nt = ''
  if ($note) { $nt = ' ' + $note + ' ' }
  $gap = $w - 4 - $t.Length - $nt.Length
  if ($gap -lt 0) { $nt = ''; $gap = [Math]::Max(0, $w - 4 - $t.Length) }
  $out[0] = $script:cLine + $tl + $dash + $bold + $script:G[15] + $t + $thin + $script:cLine + ($dash * $gap) + $cDim + $nt + $script:cLine + $dash + $tr
  for ($i = 0; $i -lt $rows.Count; $i++) { $out[$i + 1] = $script:cLine + $bar + ' ' + $rows[$i] + ' ' + $script:cLine + $bar }
  $ft = ''
  if ($foot) { $ft = ' ' + $foot + ' '; if ($ft.Length -gt $w - 4) { $ft = '' } }
  $out[$rows.Count + 1] = $script:cLine + $bl + $dash + $cDim + $ft + $script:cLine + ($dash * ($w - 4 - $ft.Length)) + $dash + $br
  return , $out
}

# Big digits and letters: 5 rows of pixels, every pixel two characters wide.
$glyph = @{
  '0' = '###', '# #', '# #', '# #', '###'; '1' = ' # ', '## ', ' # ', ' # ', '###'; '2' = '###', '  #', '###', '#  ', '###'
  '3' = '###', '  #', '###', '  #', '###'; '4' = '# #', '# #', '###', '  #', '  #'; '5' = '###', '#  ', '###', '  #', '###'
  '6' = '###', '#  ', '###', '# #', '###'; '7' = '###', '  #', '  #', ' # ', ' # '; '8' = '###', '# #', '###', '# #', '###'
  '9' = '###', '# #', '###', '  #', '###'; '.' = ' ', ' ', ' ', ' ', '#'; '-' = '   ', '   ', '###', '   ', '   '
  'L' = '#  ', '#  ', '#  ', '#  ', '###'; 'A' = '###', '# #', '###', '# #', '# #'; 'M' = '#   #', '## ##', '# # #', '#   #', '#   #'
  'I' = '#', '#', '#', '#', '#'; 'V' = '# #', '# #', '# #', '# #', ' # '; 'E' = '###', '#  ', '## ', '#  ', '###'; ' ' = ' ', ' ', ' ', ' ', ' '
}
function Big-Width([string]$s) {
  $n = 0
  foreach ($c in $s.ToCharArray()) { $n += $glyph[[string]$c][0].Length * 2 + 1 }
  return ($n - 1)
}
# $mode: 'v' vertical gradient, 'h' horizontal gradient, otherwise a fixed colour.
function Big-Text([string]$s, [string]$mode) {
  $rows = New-Object string[] 5
  $w = [Math]::Max(1, (Big-Width $s) - 1)
  for ($r = 0; $r -lt 5; $r++) {
    $sb = New-Object System.Text.StringBuilder
    if ($mode -eq 'v') { [void]$sb.Append($script:G[$r * 22]) } elseif ($mode -ne 'h') { [void]$sb.Append($mode) }
    $x = 0; $first = $true
    foreach ($c in $s.ToCharArray()) {
      if (-not $first) { [void]$sb.Append(' '); $x++ }
      $first = $false
      foreach ($p in $glyph[[string]$c][$r].ToCharArray()) {
        if ($p -eq '#') {
          if ($mode -eq 'h') { [void]$sb.Append($script:G[[Math]::Min(100, [int]($x * 100 / $w))]) }
          [void]$sb.Append($full).Append($full)
        } else { [void]$sb.Append('  ') }
        $x += 2
      }
    }
    $rows[$r] = $sb.ToString()
  }
  return , $rows
}

# Area chart of the speed: one column per sample, the latest on the right.
function Area-Chart($samples, [int]$w, [int]$h, [double]$avg) {
  $axis = 5; $cw = $w - $axis - 1
  $cnt = [Math]::Min($cw, $samples.Count); $from = $samples.Count - $cnt
  $max = 1.0
  for ($i = $from; $i -lt $samples.Count; $i++) { if ($samples[$i] -gt $max) { $max = $samples[$i] } }
  $step = 20; if ($max -gt 200) { $step = 100 } elseif ($max -gt 100) { $step = 40 }
  $top = [Math]::Ceiling($max / $step) * $step
  $lev = New-Object int[] $cw
  $off = $cw - $cnt
  for ($i = 0; $i -lt $cnt; $i++) { $lev[$off + $i] = [int][Math]::Max(1, [Math]::Round($samples[$from + $i] / $top * $h * 8)) }
  $avgRow = -1
  if ($avg -gt 0 -and $avg -le $top) { $avgRow = $h - 1 - [int][Math]::Min($h - 1, [Math]::Floor($avg / $top * $h)) }
  $out = New-Object string[] $h
  for ($r = 0; $r -lt $h; $r++) {
    $base = ($h - 1 - $r) * 8
    $lab = ''
    if ($r -eq 0) { $lab = Num $top 'F0' } elseif ($r -eq $h - 1) { $lab = '0' } elseif ($r -eq [int][Math]::Floor($h / 2) -and $h % 2 -eq 1) { $lab = Num ($top / 2) 'F0' }
    $col = $script:G[[int](100 - 100 * $r / [Math]::Max(1, $h - 1))]
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append($cDim).Append($lab.PadLeft($axis - 1)).Append(' ').Append($script:cLine).Append($bar)
    $state = 0
    for ($c = 0; $c -lt $cw; $c++) {
      $v = $lev[$c] - $base
      if ($v -gt 0) {
        if ($c -eq $cw - 1) { [void]$sb.Append($cWhite); $state = 0 } elseif ($state -ne 1) { [void]$sb.Append($col); $state = 1 }
        if ($v -gt 8) { $v = 8 }
        [void]$sb.Append($eighthsV[$v])
      } elseif ($r -eq $avgRow) {
        if ($state -ne 2) { [void]$sb.Append($cDim); $state = 2 }
        if ($c % 2) { [void]$sb.Append($dash) } else { [void]$sb.Append(' ') }
      } elseif ($r % 2 -eq 0 -and $c % 4 -eq 1) {
        if ($state -ne 3) { [void]$sb.Append($script:cLine); $state = 3 }
        [void]$sb.Append($mid)
      } else { [void]$sb.Append(' ') }
    }
    $out[$r] = $sb.ToString()
  }
  return , $out
}

# ---------------------------------------------------------------- GGUF files, layer placement, processes, sensors, NVML
# C# 5, as in Windows PowerShell 5.1: reading hundreds of thousands of strings in PowerShell would be too slow.
$code = @'
using System; using System.Collections.Generic; using System.IO; using System.Runtime.InteropServices; using System.Text; using System.Text.RegularExpressions;
namespace LlamaLive {
  public class Gguf {
    public int Blocks = 0;
    public List<string> Names = new List<string>();
    public List<long> Sizes = new List<long>();
    BinaryReader r; byte[] junk = new byte[65536]; long align = 32;
    void Skip(long n) { while (n > 0) { int k = r.Read(junk, 0, (int)Math.Min(n, (long)junk.Length)); if (k <= 0) throw new EndOfStreamException(); n -= k; } }
    string Str() { return Encoding.UTF8.GetString(r.ReadBytes(checked((int)r.ReadUInt64()))); }
    static int Width(uint t) {
      switch (t) { case 0: case 1: case 7: return 1; case 2: case 3: return 2; case 4: case 5: case 6: return 4; case 10: case 11: case 12: return 8; }
      throw new InvalidDataException("GGUF type " + t);
    }
    void Value(uint t, string key) {
      if (t == 8) { Skip((long)r.ReadUInt64()); return; }
      if (t == 9) {
        uint et = r.ReadUInt32(); long n = (long)r.ReadUInt64();
        if (et == 8 || et == 9) { for (long i = 0; i < n; i++) Value(et, ""); } else Skip(n * Width(et));
        return;
      }
      int w = Width(t);
      if (t == 4 && key.EndsWith(".block_count")) { Blocks = (int)r.ReadUInt32(); return; }
      if (t == 4 && key == "general.alignment") { align = r.ReadUInt32(); return; }
      Skip(w);
    }
    void Load(string path) {
      using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16))
      using (BufferedStream bs = new BufferedStream(fs, 1 << 20)) {
        r = new BinaryReader(bs); align = 32;
        if (r.ReadUInt32() != 0x46554747) throw new InvalidDataException("not a GGUF file");
        r.ReadUInt32();
        long nt = (long)r.ReadUInt64(), nkv = (long)r.ReadUInt64();
        for (long i = 0; i < nkv; i++) { string k = Str(); Value(r.ReadUInt32(), k); }
        List<KeyValuePair<long, string>> all = new List<KeyValuePair<long, string>>();
        for (long i = 0; i < nt; i++) {
          string n = Str(); uint nd = r.ReadUInt32(); Skip(8L * nd + 4);
          all.Add(new KeyValuePair<long, string>((long)r.ReadUInt64(), n));
        }
        long start = (bs.Position + align - 1) / align * align, end = fs.Length - start;
        all.Sort(delegate(KeyValuePair<long, string> a, KeyValuePair<long, string> b) { return a.Key.CompareTo(b.Key); });
        for (int i = 0; i < all.Count; i++) {
          Names.Add(all[i].Value);
          Sizes.Add((i + 1 < all.Count ? all[i + 1].Key : end) - all[i].Key);
        }
      }
    }
    // One file, or all the parts of a split model (-00001-of-00003.gguf).
    public static Gguf Read(string path) {
      Gguf g = new Gguf();
      Match m = Regex.Match(path, "^(.*-)(\\d{5})-of-(\\d{5})\\.gguf$");
      if (!m.Success) { g.Load(path); return g; }
      int n = int.Parse(m.Groups[3].Value);
      for (int i = 1; i <= n; i++) { int b = g.Blocks; g.Load(m.Groups[1].Value + i.ToString("D5") + "-of-" + m.Groups[3].Value + ".gguf"); if (g.Blocks == 0) g.Blocks = b; }
      return g;
    }
    public long Total() { long t = 0; foreach (long x in Sizes) t += x; return t; }
    // Card of every layer; the last entry is the output, -1 = CPU. Same float arithmetic as load_tensors in llama.cpp.
    public static int[] Assign(int layers, int ngl, double[] ts) {
      int[] o = new int[layers + 1]; int nd = ts.Length;
      float[] sp = new float[nd]; float sum = 0f;
      for (int i = 0; i < nd; i++) { sum = (float)(sum + (float)ts[i]); sp[i] = sum; }
      for (int i = 0; i < nd; i++) sp[i] = sum != 0f ? (float)(sp[i] / sum) : (float)((float)(i + 1) / nd);
      int start = Math.Max(layers + 1 - ngl, 0), act = nd == 0 ? 0 : Math.Min(ngl, layers + 1);
      for (int il = 0; il <= layers; il++) {
        o[il] = -1;
        if (il < start || il - start >= act) continue;
        float x = (float)((float)(il - start) / act); int d = 0;
        while (d < nd - 1 && sp[d] <= x) d++;
        o[il] = d;
      }
      return o;
    }
  }
  // Command line and start time of a process, also when it runs as administrator and the dashboard does not: Windows (8.1 and later)
  // only wants PROCESS_QUERY_LIMITED_INFORMATION, while WMI returns an empty line in that case.
  public static class Proc {
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int id);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern bool GetProcessTimes(IntPtr h, out long start, out long exit, out long kernel, out long user);
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, IntPtr buf, int len, out int need);
    public static string Command(int id) {
      IntPtr h = OpenProcess(0x1000, false, id);
      if (h == IntPtr.Zero) return "";
      IntPtr b = IntPtr.Zero;
      try {
        int need = 0; NtQueryInformationProcess(h, 60, IntPtr.Zero, 0, out need);
        if (need <= 0 || need > 1 << 20) need = 70000;
        b = Marshal.AllocHGlobal(need);
        if (NtQueryInformationProcess(h, 60, b, need, out need) != 0) return "";
        int bytes = (ushort)Marshal.ReadInt16(b); IntPtr s = Marshal.ReadIntPtr(b, IntPtr.Size);
        return s == IntPtr.Zero ? "" : Marshal.PtrToStringUni(s, bytes / 2);
      } finally { if (b != IntPtr.Zero) Marshal.FreeHGlobal(b); CloseHandle(h); }
    }
    // Start time (FILETIME) and CPU seconds used; null if the process cannot be opened.
    public static double[] Times(int id) {
      IntPtr h = OpenProcess(0x1000, false, id);
      if (h == IntPtr.Zero) return null;
      try { long a, x, k, u; if (!GetProcessTimes(h, out a, out x, out k, out u)) return null; return new double[] { a, (k + u) / 1e7 }; }
      finally { CloseHandle(h); }
    }
  }
  // Total CPU load since the previous call, from 0 to 1; -1 if unknown.
  public static class Cpu {
    [DllImport("kernel32.dll")] static extern bool GetSystemTimes(out long idle, out long kernel, out long user);
    static long lastIdle = 0, lastAll = 0;
    public static double Load() {
      long i, k, u; if (!GetSystemTimes(out i, out k, out u)) return -1;
      long all = k + u, da = all - lastAll, di = i - lastIdle; bool first = lastAll == 0; lastAll = all; lastIdle = i;
      return first || da <= 0 ? -1 : Math.Max(0.0, Math.Min(1.0, 1.0 - (double)di / da));
    }
  }
  // CPU temperature (C) and power (W), read in the background every 2 seconds from a hardware monitor that is already running.
  public static class Sensors {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr OpenFileMapping(uint access, bool inherit, string name);
    [DllImport("kernel32.dll")] static extern IntPtr MapViewOfFile(IntPtr map, uint access, uint high, uint low, UIntPtr bytes);
    [DllImport("kernel32.dll")] static extern bool UnmapViewOfFile(IntPtr view);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern UIntPtr VirtualQuery(IntPtr address, out Region region, UIntPtr size);
    [StructLayout(LayoutKind.Sequential)] struct Region { public IntPtr Base, AllocBase; public uint AllocProtect; public IntPtr Size; public uint State, Protect, Type; }
    static readonly object gate = new object();
    static double temp = -1, power = -1; static string source = ""; static DateTime at = DateTime.MinValue; static System.Threading.Thread worker;
    static DateTime webRetry = DateTime.MinValue;
    public static int WebPort = 8085;
    public static void Start() {
      if (worker != null) return;
      worker = new System.Threading.Thread(delegate() { while (true) { try { Poll(); } catch (Exception) { } System.Threading.Thread.Sleep(2000); } });
      worker.IsBackground = true; worker.Start();
    }
    // Temperature, power and source; values older than 15 seconds do not count.
    public static object[] Get() { lock (gate) { bool old = (DateTime.UtcNow - at).TotalSeconds > 15; return new object[] { old ? -1.0 : temp, old ? -1.0 : power, old ? "" : source }; } }
    public static void Poll() {
      double t = -1, p = -1; string from = "";
      for (int i = 0; i < 3 && (t < 0 || p < 0); i++) {
        double t1 = -1, p1 = -1; string name = i == 0 ? "HWiNFO" : i == 1 ? "LibreHardwareMonitor" : "MSI Afterburner";
        try { if (i == 0) Hwinfo(ref t1, ref p1); else if (i == 1) Web(ref t1, ref p1); else Afterburner(ref t1, ref p1); } catch (Exception) { }
        bool used = false;
        if (t < 0 && t1 > 0 && t1 < 150) { t = t1; used = true; }
        if (p < 0 && p1 > 0 && p1 < 2000) { p = p1; used = true; }
        if (used) from = from == "" ? name : from + ", " + name;
      }
      if (from != "") lock (gate) { temp = t; power = p; source = from; at = DateTime.UtcNow; }
    }
    static byte[] Shared(string name) {
      IntPtr map = OpenFileMapping(4, false, name); if (map == IntPtr.Zero) return null;
      IntPtr view = IntPtr.Zero;
      try {
        view = MapViewOfFile(map, 4, 0, 0, UIntPtr.Zero); if (view == IntPtr.Zero) return null;
        Region r; if (VirtualQuery(view, out r, new UIntPtr((uint)Marshal.SizeOf(typeof(Region)))) == UIntPtr.Zero) return null;
        byte[] b = new byte[(int)Math.Min(r.Size.ToInt64(), 8L << 20)]; Marshal.Copy(view, b, 0, b.Length); return b;
      } finally { if (view != IntPtr.Zero) UnmapViewOfFile(view); CloseHandle(map); }
    }
    static string Text(byte[] b, int at, int max) { int n = 0; while (n < max && at + n < b.Length && b[at + n] != 0) n++; return Encoding.ASCII.GetString(b, at, n); }
    // The program keeps updating the time of its last reading: if it stands still for 30 seconds, the data are stale.
    static readonly long[] stamp = new long[2]; static readonly DateTime[] moved = new DateTime[2];
    static bool Fresh(int who, long time) { if (time != stamp[who]) { stamp[who] = time; moved[who] = DateTime.UtcNow; } return (DateTime.UtcNow - moved[who]).TotalSeconds < 30; }
    // Position of a name in the list of known names, best first.
    static int Rank(string name, string[] order) { for (int i = 0; i < order.Length; i++) if (string.Equals(name.Trim(), order[i], StringComparison.OrdinalIgnoreCase)) return i; return int.MaxValue; }
    static readonly string[] Temps = { "CPU (Tctl/Tdie)", "Core (Tctl/Tdie)", "CPU (Tctl)", "Core (Tctl)", "CPU Die (average)", "Core (Tdie)", "CPU Package", "CPU temperature" };
    static readonly string[] Powers = { "CPU Package Power", "Package", "CPU Package", "CPU PPT", "CPU power" };
    static void Hwinfo(ref double t, ref double p) {
      byte[] b = Shared("Global\\HWiNFO_SENS_SM2"); if (b == null || b.Length < 44 || BitConverter.ToUInt32(b, 0) != 0x53695748) return;
      if (!Fresh(0, BitConverter.ToInt64(b, 12))) return;
      long start = BitConverter.ToUInt32(b, 32), size = BitConverter.ToUInt32(b, 36), n = BitConverter.ToUInt32(b, 40); int bt = int.MaxValue, bp = int.MaxValue;
      if (size < 292) return;
      for (long i = 0; i < n && start + (i + 1) * size <= b.Length; i++) {
        int o = (int)(start + i * size); uint kind = BitConverter.ToUInt32(b, o); if (kind != 1 && kind != 5) continue;
        string name = Text(b, o + 12, 128); double v = BitConverter.ToDouble(b, o + 284);
        if (kind == 1) { int k = Rank(name, Temps); if (k < bt) { bt = k; t = v; } } else { int k = Rank(name, Powers); if (k < bp) { bp = k; p = v; } }
      }
    }
    static void Afterburner(ref double t, ref double p) {
      byte[] b = Shared("MAHMSharedMemory"); if (b == null || b.Length < 32 || BitConverter.ToUInt32(b, 0) != 0x4D41484D) return;
      if (!Fresh(1, BitConverter.ToUInt32(b, 20))) return;
      long start = BitConverter.ToUInt32(b, 8), n = BitConverter.ToUInt32(b, 12), size = BitConverter.ToUInt32(b, 16); if (size < 1304) return;
      for (long i = 0; i < n && start + (i + 1) * size <= b.Length; i++) {
        int o = (int)(start + i * size); string name = Text(b, o, 260); float v = BitConverter.ToSingle(b, o + 1300);
        if (string.Equals(name, "CPU temperature", StringComparison.OrdinalIgnoreCase)) t = v; else if (string.Equals(name, "CPU power", StringComparison.OrdinalIgnoreCase)) p = v;
      }
    }
    // LibreHardwareMonitor: http://localhost:8085/data.json. If it does not answer, it is tried again every 15 seconds.
    static void Web(ref double t, ref double p) {
      if (DateTime.UtcNow < webRetry) return;
      webRetry = DateTime.UtcNow.AddSeconds(15); string json;
      using (System.Net.Sockets.TcpClient c = new System.Net.Sockets.TcpClient()) {
        IAsyncResult a = c.BeginConnect("127.0.0.1", WebPort, null, null);
        if (!a.AsyncWaitHandle.WaitOne(1500)) return;
        c.EndConnect(a); c.ReceiveTimeout = 3000; c.SendTimeout = 1500;
        using (System.Net.Sockets.NetworkStream s = c.GetStream()) {
          byte[] q = Encoding.ASCII.GetBytes("GET /data.json HTTP/1.0\r\nHost: localhost:" + WebPort + "\r\nConnection: close\r\n\r\n"); s.Write(q, 0, q.Length);
          using (StreamReader sr = new StreamReader(s, Encoding.UTF8)) json = sr.ReadToEnd();
        }
      }
      if (json.IndexOf("\"Children\"") < 0) return;
      int bt = int.MaxValue, bp = int.MaxValue;
      foreach (Match m in Regex.Matches(json, "\\{[^{}]*\\}")) {
        string name = Field(m.Value, "Text"), value = Field(m.Value, "Value"), id = Field(m.Value, "SensorId");
        if (id != "" && id.IndexOf("cpu", StringComparison.OrdinalIgnoreCase) < 0) continue;
        Match v = Regex.Match(value, "^\\s*(-?\\d+)(?:[.,](\\d+))?\\s*(\\S*)"); if (!v.Success) continue;
        double x = double.Parse(v.Groups[1].Value + "." + (v.Groups[2].Success ? v.Groups[2].Value : "0"), System.Globalization.CultureInfo.InvariantCulture); string unit = v.Groups[3].Value;
        if (x <= 0) continue;
        if (unit.EndsWith("C") || unit.EndsWith("F")) { int k = Math.Min(Rank(name, Temps), Code(id, "temperature", 2, 1, 0)); if (k < bt) { bt = k; t = unit.EndsWith("F") ? (x - 32) / 1.8 : x; } }
        else if (unit == "W") { int k = Math.Min(Rank(name, Powers), Code(id, "power", 0)); if (k < bp) { bp = k; p = x; } }
      }
      if (t > 0 || p > 0) webRetry = DateTime.MinValue;
    }
    // Sensors can be renamed in LibreHardwareMonitor, their identifiers cannot: on Ryzen /amdcpu/0/temperature/2 is Tctl/Tdie (1 Tdie,
    // 0 Tctl) and /amdcpu/0/power/0 is the package power.
    static int Code(string id, string kind, params int[] order) {
      Match m = Regex.Match(id, "^/amdcpu/\\d+/" + kind + "/(\\d+)$"); if (!m.Success) return int.MaxValue;
      int k = Array.IndexOf(order, int.Parse(m.Groups[1].Value)); return k < 0 ? int.MaxValue : 100 + k;
    }
    static string Field(string node, string name) {
      Match m = Regex.Match(node, "\"" + name + "\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\""); if (!m.Success) return "";
      return Regex.Replace(m.Groups[1].Value, "\\\\u([0-9A-Fa-f]{4})", delegate(Match u) { return ((char)Convert.ToInt32(u.Groups[1].Value, 16)).ToString(); }).Replace("\\/", "/");
    }
  }
  public static class Nvml {
    [DllImport("nvml.dll")] static extern int nvmlInit_v2();
    [DllImport("nvml.dll")] static extern int nvmlShutdown();
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetHandleByIndex_v2(uint i, out IntPtr dev);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetMemoryBusWidth(IntPtr dev, out uint bits);
    // Memory bus width of every card, in nvidia-smi order; 0 if the driver does not report it.
    public static int[] BusWidths(int n) {
      int[] w = new int[n];
      if (nvmlInit_v2() != 0) return w;
      try { for (int i = 0; i < n; i++) { IntPtr h; uint b; if (nvmlDeviceGetHandleByIndex_v2((uint)i, out h) == 0 && nvmlDeviceGetMemoryBusWidth(h, out b) == 0) w[i] = (int)b; } }
      finally { nvmlShutdown(); }
      return w;
    }
  }
}
'@
$script:native = $true
try { Add-Type -TypeDefinition $code -ErrorAction Stop } catch { $script:native = $false }

$rxExp = New-Object regex '\.ffn_(up|down|gate|gate_up)_(ch|)exps'
$rxDense = New-Object regex '\.ffn_(up|down|gate)\.'
$rxInput = New-Object regex '^(token_embd|per_layer_token_embd|position_embd|token_types|value_embd)\b'

# llama-server options that decide where every part goes. The tensor rules keep the order of the command line.
function Read-Options([string]$cmd) {
  $a = @([regex]::Matches($cmd, '"([^"]*)"|(\S+)') | ForEach-Object { if ($_.Groups[1].Success) { $_.Groups[1].Value } else { $_.Groups[2].Value } })
  $o = @{ Model = ''; Draft = ''; Mm = ''; MmGpu = $true; MmDev = ''; Dev = ''; DevD = ''; Ngl = 'auto'; NglD = 'auto'; Ts = ''; Sm = 'layer'; Mg = 0; Fit = $true; Cache = 0; MoeFit = $false; Rules = @() }
  for ($i = 1; $i -lt $a.Count; $i++) {
    $v = ''; if ($i + 1 -lt $a.Count) { $v = $a[$i + 1] }
    switch -CaseSensitive ($a[$i]) {
      { $_ -cin '-m', '--model' } { $o.Model = $v; $i++; break }
      { $_ -cin '-md', '--model-draft', '--spec-draft-model' } { $o.Draft = $v; $i++; break }
      { $_ -cin '-mm', '--mmproj' } { $o.Mm = $v; $i++; break }
      { $_ -cin '--no-mmproj', '--no-mmproj-auto' } { $o.Mm = ''; break }
      '--no-mmproj-offload' { $o.MmGpu = $false; break }
      '--mmproj-offload' { $o.MmGpu = $true; break }
      { $_ -cin '-mmdev', '--mmproj-device' } { $o.MmDev = $v; $o.MmGpu = ($v -ne 'none'); $i++; break }
      { $_ -cin '-dev', '--device' } { $o.Dev = $v; $i++; break }
      { $_ -cin '-devd', '--device-draft', '--spec-draft-device' } { $o.DevD = $v; $i++; break }
      { $_ -cin '-ngl', '--gpu-layers', '--n-gpu-layers' } { $o.Ngl = $v; $i++; break }
      { $_ -cin '-ngld', '--gpu-layers-draft', '--n-gpu-layers-draft', '--spec-draft-ngl' } { $o.NglD = $v; $i++; break }
      { $_ -cin '-ts', '--tensor-split' } { $o.Ts = $v; $i++; break }
      { $_ -cin '-sm', '--split-mode' } { $o.Sm = $v; $i++; break }
      { $_ -cin '-mg', '--main-gpu' } { $o.Mg = [int]$v; $i++; break }
      { $_ -cin '-fit', '--fit' } { $o.Fit = ($v -ne 'off'); $i++; break }
      '--moe-cache-mib' { $o.Cache = [int]$v; $i++; break }
      '--moe-cache-fit' { $o.MoeFit = $true; break }
      { $_ -cin '-cmoe', '--cpu-moe' } { $o.Rules += @{ Rx = $rxExp; Below = [int]::MaxValue; To = 'CPU' }; break }
      { $_ -cin '-ncmoe', '--n-cpu-moe' } { $o.Rules += @{ Rx = $rxExp; Below = [int]$v; To = 'CPU' }; $i++; break }
      { $_ -cin '-ncffn', '--n-cpu-ffn' } { $o.Rules += @{ Rx = $rxDense; Below = [int]$v; To = 'CPU' }; $i++; break }
      { $_ -cin '-ot', '--override-tensor' } {
        foreach ($x in $v.Split(',')) { $k = $x.LastIndexOf('='); if ($k -gt 0) { $o.Rules += @{ Rx = (New-Object regex $x.Substring(0, $k)); Below = -1; To = $x.Substring($k + 1) } } }
        $i++; break
      }
    }
  }
  return $o
}
function Layer-Count([string]$v) { $n = 0; if ([int]::TryParse($v, [ref]$n) -and $n -ge 0) { return $n }; return 100000 }
# 0,1,2,7 -> 0-2, 7
function Ranges([int[]]$n) {
  $t = @(); $i = 0
  while ($i -lt $n.Count) { $j = $i; while ($j + 1 -lt $n.Count -and $n[$j + 1] -eq $n[$j] + 1) { $j++ }; if ($j -gt $i) { $t += ('{0}-{1}' -f $n[$i], $n[$j]) } else { $t += [string]$n[$i] }; $i = $j + 1 }
  return ($t -join ', ')
}

# Full placement: $plan.Dev['CUDA0'] and $plan.Ram are lists of parts (Kind, Text, MiB). $null if it cannot be computed.
function New-Plan([string]$cmd, [int]$cards) {
  $o = Read-Options $cmd
  if (-not $script:native -or -not $o.Model) { return $null }
  $g = [LlamaLive.Gguf]::Read($o.Model)
  $n = $g.Blocks
  $names = @(); if ($o.Dev) { if ($o.Dev -ne 'none') { $names = @($o.Dev.Split(',')) } } else { for ($i = 0; $i -lt $cards; $i++) { $names += ('CUDA' + $i) } }
  $approx = ($o.Fit -and $o.Ngl -eq 'auto' -and $names.Count -gt 0)
  $ts = New-Object double[] $names.Count
  if ($o.Sm -eq 'none') { if ($names.Count) { $ts[$o.Mg] = 1 } }
  elseif ($o.Ts) { $f = $o.Ts -split '[,/]'; for ($i = 0; $i -lt $names.Count -and $i -lt $f.Count; $i++) { $ts[$i] = D $f[$i] } }
  elseif ($names.Count -eq 1) { $ts[0] = 1 }
  elseif ($names.Count) { $approx = $true; for ($i = 0; $i -lt $names.Count; $i++) { $ts[$i] = 1; $c = Card-Of $names[$i]; if ($c -ge 0) { $ts[$i] = [Math]::Max(1, @($script:Gpu)[$c].Total) } } }
  $home0 = [LlamaLive.Gguf]::Assign($n, (Layer-Count $o.Ngl), $ts)
  if ($o.MoeFit -and @($o.Rules | Where-Object { [object]::ReferenceEquals($_.Rx, $rxExp) }).Count -eq 0) { $o.Rules += @{ Rx = $rxExp; Below = [int]::MaxValue; To = 'CPU' }; $approx = $true }
  $dev = @{}; foreach ($x in $names) { $dev[$x] = @{ Layers = @(); Weights = 0L; Output = 0L; HostExp = 0L; ExpLayers = @{}; Extra = @() } }
  $cpu = @{ Table = 0L; Exp = 0L; ExpLayers = @{}; Layers = 0L; LayerNo = @(); Other = 0L }
  for ($il = 0; $il -lt $n; $il++) { if ($home0[$il] -ge 0) { $dev[$names[$home0[$il]]].Layers += $il } else { $cpu.LayerNo += $il } }
  $hasOut = $g.Names.Contains('output.weight')
  for ($t = 0; $t -lt $g.Names.Count; $t++) {
    $nm = $g.Names[$t]; $sz = $g.Sizes[$t]; $il = -1
    if ($nm.StartsWith('blk.')) { $il = [int]$nm.Substring(4, $nm.IndexOf('.', 4) - 4) }
    $isIn = ($il -lt 0 -and $rxInput.IsMatch($nm))
    $slot = $n; if ($il -ge 0) { $slot = [Math]::Min($il, $n) }
    $at = 'CPU'; $own = ''
    if (-not $isIn -and $home0[$slot] -ge 0) { $own = $names[$home0[$slot]]; $at = $own }
    foreach ($r in $o.Rules) {
      if ($r.Below -ge 0 -and ($il -lt 0 -or $il -ge $r.Below)) { continue }
      if ($r.Rx.IsMatch($nm)) { $at = $r.To; break }
    }
    if ($dev.ContainsKey($at)) { if ($il -ge 0) { $dev[$at].Weights += $sz; if ($rxExp.IsMatch($nm)) { $dev[$at].HasExp = $true } } else { $dev[$at].Output += $sz } }
    elseif ($isIn) { $cpu.Table += $sz }
    elseif ($il -ge 0 -and $rxExp.IsMatch($nm)) { $cpu.Exp += $sz; $cpu.ExpLayers[$il] = 1; if ($own) { $dev[$own].HostExp += $sz; $dev[$own].ExpLayers[$il] = 1 } }
    elseif ($il -ge 0 -and -not $own) { $cpu.Layers += $sz }
    else { $cpu.Other += $sz }
    # without output.weight llama.cpp uses a copy of the token table for the output
    if ($isIn -and -not $hasOut -and $nm -eq 'token_embd.weight' -and $home0[$n] -ge 0) { $dev[$names[$home0[$n]]].Output += $sz }
  }
  $ram = @()
  if ($cpu.Table) { $ram += @{ Kind = 'table'; Text = 'token table'; MiB = $cpu.Table / 1MB } }
  if ($cpu.LayerNo.Count) { $ram += @{ Kind = 'layers'; Text = ('{0} layers ({1})' -f $cpu.LayerNo.Count, (Ranges $cpu.LayerNo)); MiB = $cpu.Layers / 1MB } }
  if ($cpu.Exp) { $ram += @{ Kind = 'cache'; Text = ('experts of {0} layers' -f $cpu.ExpLayers.Count); MiB = $cpu.Exp / 1MB } }
  if ($cpu.Other) { $ram += @{ Kind = 'output'; Text = 'other weights'; MiB = $cpu.Other / 1MB } }

  if ($o.Draft) {
    $gd = [LlamaLive.Gguf]::Read($o.Draft)
    $dn = $names; if ($o.DevD) { $dn = @(); if ($o.DevD -ne 'none') { $dn = @($o.DevD.Split(',')) } }
    $dt = New-Object double[] $dn.Count
    if ($dn.Count -eq 1) { $dt[0] = 1 } else { for ($i = 0; $i -lt $dn.Count; $i++) { if ($i -lt $ts.Count) { $dt[$i] = $ts[$i] } } }
    $dh = [LlamaLive.Gguf]::Assign($gd.Blocks, (Layer-Count $o.NglD), $dt); $sum = @{}
    for ($t = 0; $t -lt $gd.Names.Count; $t++) {
      $nm = $gd.Names[$t]; $slot = $gd.Blocks; $at = 'CPU'
      if ($nm.StartsWith('blk.')) { $slot = [Math]::Min($gd.Blocks, [int]$nm.Substring(4, $nm.IndexOf('.', 4) - 4)) }
      if (-not $rxInput.IsMatch($nm) -and $dh[$slot] -ge 0) { $at = $dn[$dh[$slot]] }
      $sum[$at] += $gd.Sizes[$t]
    }
    foreach ($k in @($sum.Keys)) { $x = @{ Kind = 'drafter'; Text = 'drafter'; MiB = $sum[$k] / 1MB }; if ($k -eq 'CPU') { $ram += $x } else { if (-not $dev.ContainsKey($k)) { $dev[$k] = @{ Layers = @(); Weights = 0L; Output = 0L; HostExp = 0L; ExpLayers = @{}; Extra = @() } }; $dev[$k].Extra += $x } }
  }
  if ($o.Mm) {
    $x = @{ Kind = 'images'; Text = 'image reader'; MiB = [LlamaLive.Gguf]::Read($o.Mm).Total() / 1MB }
    $k = ''; if ($o.MmGpu) { if ($o.MmDev) { $k = $o.MmDev } elseif ($names.Count) { $k = $names[0] } }
    if ($k) { if (-not $dev.ContainsKey($k)) { $dev[$k] = @{ Layers = @(); Weights = 0L; Output = 0L; HostExp = 0L; ExpLayers = @{}; Extra = @() } }; $dev[$k].Extra += $x } else { $ram += $x }
  }
  # expert cache: split like -ts among the cards that have experts in RAM
  # (a card can appear several times in -dev: the share of the first one counts)
  $first = @{}; for ($i = 0; $i -lt $names.Count; $i++) { if (-not $first.ContainsKey($names[$i]) -and $dev[$names[$i]].HostExp -gt 0) { $first[$names[$i]] = $ts[$i] } }
  $cs = 0.0; foreach ($k in $first.Keys) { $cs += $first[$k] }
  $res = @{ Layers = $n; Approx = $approx; Dev = @{}; Ram = $ram; Share = @{}; CacheMiB = $o.Cache; Mode = $o.Sm }
  foreach ($k in $first.Keys) { if ($cs -gt 0) { $res.Share[$k] = $first[$k] / $cs } }
  foreach ($k in @($dev.Keys)) {
    $d = $dev[$k]; $parts = @()
    if ($d.Layers.Count) {
      $tx = ('{0} layers ({1})' -f $d.Layers.Count, (Ranges $d.Layers)); if ($d.Layers.Count -eq 1) { $tx = 'layer ' + $d.Layers[0] }
      if ($d.HostExp -gt 0) { if ($d.HasExp) { $tx += (', experts of {0} in RAM' -f $d.ExpLayers.Count) } else { $tx += ', experts in RAM' } }
      $parts += @{ Kind = 'layers'; Text = $tx; MiB = $d.Weights / 1MB }
    } elseif ($d.Weights) { $parts += @{ Kind = 'layers'; Text = 'moved weights'; MiB = $d.Weights / 1MB } }
    if ($d.Output -gt 0) { $parts += @{ Kind = 'output'; Text = 'output'; MiB = $d.Output / 1MB } }
    $res.Dev[$k] = @($parts) + @($d.Extra)
  }
  return $res
}

# CUDA numbers the cards from the most capable one, nvidia-smi by slot: CUDA0 can be the second row of nvidia-smi.
$script:cards = @(); $script:order = @()
function Card-Of([string]$name) {
  if ($name -notmatch '^CUDA(\d+)$') { return -1 }
  $i = [int]$Matches[1]; if ($i -lt $script:cards.Count) { return $script:cards[$i] }; return -1
}
function Order-Cards {
  $n = @($script:Gpu).Count
  if ($script:cards.Count -eq $n) { return }
  $cap = @{}; for ($i = 0; $i -lt $n; $i++) { $cap[$i] = 0.0 }
  if ($n -gt 1) {
    try { $r = @(& $nvsmi '--query-gpu=compute_cap' '--format=csv,noheader' 2>$null); for ($i = 0; $i -lt $n -and $i -lt $r.Count; $i++) { $v = 0.0; if ([double]::TryParse(([string]$r[$i]).Trim(), [System.Globalization.NumberStyles]::Float, $inv, [ref]$v)) { $cap[$i] = $v } } } catch { }
  }
  $script:order = @(0..($n - 1) | Sort-Object @{ Expression = { $cap[$_] }; Descending = $true }, @{ Expression = { $_ } })
  $script:cards = $script:order
}
# Cross-check: once the model is loaded, every card must have at least the weights we assign to it in use. If not, the reverse order is
# tried; if that fails too, the weights are not all in VRAM (Windows moved some to RAM) and the panel says so.
function Test-Cards {
  $p = $script:Plan
  if ($null -eq $p -or -not $script:S.Loaded -or $script:cards.Count -lt 1 -or $p.At -eq $script:gpuTick) { return }
  $p.At = $script:gpuTick; $p.Low = $false
  $fits = { foreach ($k in $p.Dev.Keys) { $c = Card-Of $k; $m = 0.0; foreach ($x in $p.Dev[$k]) { $m += $x.MiB }; if ($c -lt 0 -or $m -gt @($script:Gpu)[$c].Used + 64) { return $false } }; return $true }
  $script:cards = $script:order
  if (& $fits) { return }
  if ($script:order.Count -gt 1) { $rev = @($script:order); [Array]::Reverse($rev); $script:cards = $rev; if (& $fits) { return }; $script:cards = $script:order }
  $p.Low = $true
}
# Theme by model (-ModelTheme), otherwise the chosen one. It applies when the model changes, so the T key can still change it.
$script:homeTheme = $Theme; $script:themeFor = ''; $script:rules = @()
foreach ($x in $ModelTheme.Split(',')) {
  $k = $x.LastIndexOf('='); if ($k -le 0) { continue }
  $n = @($themes.Keys | Where-Object { $_ -eq $x.Substring($k + 1).Trim() })
  if ($n.Count) { $script:rules += @{ Rx = $x.Substring(0, $k).Trim(); Theme = $n[0] } } else { Write-Warning ('-ModelTheme: unknown theme in "{0}"' -f $x) }
}
function Model-Theme { if ($script:S.Model) { foreach ($r in $script:rules) { if ($script:S.Model -match $r.Rx) { return $r.Theme } } }; return '' }
function Update-Theme {
  $m = $script:S.Model
  if ($script:P.Id -eq 0 -or -not $m -or $m -eq $script:themeFor) { return }
  $script:themeFor = $m
  $want = Model-Theme; if (-not $want) { $want = $script:homeTheme }
  if ($want -ne $script:themeName) { Set-Theme $want }
}
$script:Plan = $null; $script:planFor = ''; $script:planTick = 0
function Update-Plan {
  $p = $script:P
  if ($p.Id -eq 0) { $script:Plan = $null; $script:planFor = ''; return }
  $for = '{0}|{1}' -f $p.Id, @($script:Gpu).Count
  if ($script:planFor -ne $for) {
    $script:planFor = $for; $script:Plan = $null; $script:planTick++
    if ($p.Cmd) { try { $script:Plan = New-Plan $p.Cmd @($script:Gpu).Count } catch { $script:Plan = $null } }
  }
  Test-Cards
}

# ---------------------------------------------------------------- state and log reading
function New-State {
  return @{
    Status = 'OFFLINE'; Loaded = $false; Model = ''; Draft = ''; Ctx = 0; DraftMax = 0
    Task = -1; Seen = 0; LaunchRel = 0.0; LastRel = 0.0; Offset = $null
    PromptTotal = 0; PromptKnown = $false; PromptFrac = 0.0; ReadTps = 0.0; Gen = 0; Tg = 0.0; Now = 0.0
    PrevPrompt = 0
    Samples = (New-Object System.Collections.Generic.List[double]); Peak = 0.0; Low = 0.0
    MoeCache = 0; Reqs = 0; TokOut = 0L; MsOut = 0.0; TokIn = 0L; MsIn = 0.0; Longest = 0
    DrAcc = 0L; DrGen = 0L; LastAcc = -1.0; LastMean = 0.0
    Cur = $null; Recent = (New-Object System.Collections.Generic.List[object]); Accs = (New-Object System.Collections.Generic.List[double]); Err = ''; ErrRel = 0.0; Ub = ''
  }
}
$script:S = New-State
$script:pos = 0L; $script:rest = ''; $script:logNo = 0
$script:P = @{ Id = 0; Start = $null; Cmd = ''; Log = ''; Port = ''; Ctk = ''; Ctv = ''; Ub = ''; Ngram = $false; Ram = 0.0; Cpu = 0.0; CpuT = 0.0; At = $null; Follow = $false; Known = $false }
$script:Gpu = @()
$script:Bench = $null; $script:refTimes = $null; $script:refFor = ''
$script:sysRam = $null

$rxAnsi = New-Object regex ("$e\[[0-9;]*m")
$rxTime = New-Object regex '^(\d+)\.(\d\d)\.(\d\d\d)\.(\d\d\d) (\w) (.*)$'
$rxGen = New-Object regex 'task (\d+) \| n_gen =\s*(\d+), tg =\s*([\d.]+) t/s, tg_3s =\s*([\d.]+)'
$rxRead = New-Object regex 'task (\d+) \| prompt processing, n_tokens =\s*(\d+), progress = ([\d.]+), t =\s*([\d.]+) s / ([\d.]+)'
$rxEval = New-Object regex '\|\s+(prompt eval|eval) time =\s*([\d.]+) ms /\s*(\d+) tokens'
$rxAcc = New-Object regex 'draft acceptance = ([\d.]+) \(\s*(\d+) accepted /\s*(\d+) generated\), mean len =\s*([\d.]+)'
$rxStop = New-Object regex 'stop processing: n_tokens = (\d+), truncated = (\d+)'
$rxTask = New-Object regex 'task (\d+) \| processing task'

function D([string]$s) { return [double]::Parse($s, $inv) }

function Read-LogLine([string]$raw, [bool]$live) {
  $s = $script:S
  $m = $rxTime.Match($rxAnsi.Replace($raw, '').TrimEnd("`r"))
  if (-not $m.Success) { return }
  $rel = [int]$m.Groups[1].Value * 60 + [int]$m.Groups[2].Value + [int]$m.Groups[3].Value / 1000.0
  $s.LastRel = $rel
  if ($live) {
    $o = ([datetime]::UtcNow - [datetime]'2020-01-01').TotalSeconds - $rel
    if ($null -eq $s.Offset -or $o -lt $s.Offset) { $s.Offset = $o }
  }
  $lvl = $m.Groups[5].Value; $x = $m.Groups[6].Value
  if ($lvl -eq 'E') { $s.Err = $x; $s.ErrRel = $rel }
  if ($x.StartsWith('slot')) {
    if ($x.Contains('n_gen =')) {
      $g = $rxGen.Match($x)
      if ($g.Success) {
        $s.Status = 'GENERATING'; $s.Gen = [int]$g.Groups[2].Value; $s.Tg = D $g.Groups[3].Value; $s.Now = D $g.Groups[4].Value
        $s.Samples.Add($s.Now); $s.Seen++
        if ($s.Samples.Count -gt 4000) { $s.Samples.RemoveRange(0, 1000) }
        if ($s.Now -gt $s.Peak) { $s.Peak = $s.Now }
        if ($s.Low -eq 0 -or $s.Now -lt $s.Low) { $s.Low = $s.Now }
      }
      return
    }
    if ($x.Contains('prompt processing,')) {
      $g = $rxRead.Match($x)
      if ($g.Success) {
        $s.Status = 'READING'; $s.PromptFrac = D $g.Groups[3].Value; $s.ReadTps = D $g.Groups[5].Value
        $n = [int]$g.Groups[2].Value
        if ($s.PromptFrac -ge 0.995) { $s.PromptTotal = $n; $s.PromptFrac = 1.0 } elseif ($s.PromptFrac -gt 0) { $s.PromptTotal = [int]($n / $s.PromptFrac) }
        $s.PromptKnown = $true
      }
      return
    }
    if ($x.Contains('processing task')) {
      $g = $rxTask.Match($x)
      if ($g.Success) {
        $s.Task = [int]$g.Groups[1].Value; $s.LaunchRel = $rel; $s.Status = 'READING'; $s.Gen = 0; $s.Tg = 0.0
        $s.PromptFrac = 0.0; $s.PromptKnown = $false; $s.PromptTotal = $s.PrevPrompt
        $s.Cur = @{ Task = $s.Task; In = 0; InMs = 0.0; Out = 0; OutMs = 0.0; Acc = -1.0; AccN = 0L; DrN = 0L; Total = 0; Sec = 0.0 }
      }
      return
    }
    $c = $s.Cur
    if ($null -eq $c) { return }
    if ($x.Contains('eval time =')) {
      $g = $rxEval.Match($x)
      if ($g.Success) {
        if ($g.Groups[1].Value -eq 'eval') { $c.OutMs = D $g.Groups[2].Value; $c.Out = [int]$g.Groups[3].Value }
        else { $c.InMs = D $g.Groups[2].Value; $c.In = [int]$g.Groups[3].Value }
      }
    } elseif ($x.Contains('draft acceptance')) {
      $g = $rxAcc.Match($x)
      if ($g.Success) {
        $c.Acc = D $g.Groups[1].Value; $s.LastAcc = $c.Acc; $s.LastMean = D $g.Groups[4].Value
        $c.AccN = [long]$g.Groups[2].Value; $c.DrN = [long]$g.Groups[3].Value
      }
    } elseif ($x.Contains('stop processing')) {
      $g = $rxStop.Match($x)
      if ($g.Success) { $c.Total = [int]$g.Groups[1].Value }
      $c.Sec = $rel - $s.LaunchRel
      if ($c.Out -gt 0) {
        if ($c.DrN -gt 0) { $s.DrAcc += $c.AccN; $s.DrGen += $c.DrN; $s.Accs.Add($c.Acc) }
        $s.Reqs++; $s.TokOut += $c.Out; $s.MsOut += $c.OutMs; $s.TokIn += $c.In; $s.MsIn += $c.InMs
        if ($c.Out -gt $s.Longest) { $s.Longest = $c.Out }
        # final average of the answer: the last progress line stops up to 3 seconds before the end, and answers under 3 seconds have none
        if ($c.OutMs -gt 0 -and $c.Out -ge 3) {
          $v = $c.Out / $c.OutMs * 1000; $s.Tg = $v; if ($s.Gen -eq 0) { $s.Now = $v }
          # the average of a whole answer is a sample too, the only one if the answer is short
          if ($c.Out -ge 20) { if ($v -gt $s.Peak) { $s.Peak = $v }; if ($s.Low -eq 0 -or $v -lt $s.Low) { $s.Low = $v } }
        }
        $s.PrevPrompt = [Math]::Max(0, $c.Total - $c.Out)
        $s.PromptTotal = $s.PrevPrompt; $s.Gen = $c.Out
        if ($c.InMs -gt 0) { $s.ReadTps = $c.In / $c.InMs * 1000 }
        $s.Recent.Insert(0, $c)
        if ($s.Recent.Count -gt 40) { $s.Recent.RemoveAt(40) }
      }
      $s.Cur = $null; $s.Status = 'IDLE'
    }
    return
  }
  if ($x.Contains('loading model ''')) { $s.Status = 'LOADING'; $s.Model = Leaf ($x -replace '^.*loading model ''(.*)''.*$', '$1') }
  elseif ($x.Contains('loading draft model ''')) { $s.Draft = Leaf ($x -replace '^.*loading draft model ''(.*)''.*$', '$1') }
  elseif ($x -match 'n_ctx_slot = (\d+)') { $s.Ctx = [int]$Matches[1] }
  elseif ($x -match '- n_max=(\d+)') { $s.DraftMax = [int]$Matches[1] }
  elseif ($x -match '--moe-cache-mib\s+: (\d+)') { $s.MoeCache = [int]$Matches[1] }
  elseif ($x -match 'moe_cache_fit: same as: .*\s-ub (\d+)') { $s.Ub = $Matches[1] }
  elseif ($x.Contains('model loaded')) { $s.Loaded = $true; if ($s.Status -eq 'LOADING') { $s.Status = 'IDLE' } }
}
function Leaf([string]$p) { return ($p -split '[\\/]')[-1] }

# Reads the new lines, opening and closing the file every time: the server stays free to rewrite it.
function Update-Log {
  $f = $script:P.Log
  if (-not $f -or -not (Test-Path -LiteralPath $f)) { return }
  try {
    # a server that has just started has not emptied the previous log yet: that text is not its own. Only in the first 15 seconds,
    # because Windows guarantees the time of a file only once it is closed.
    if (-not $LogFile -and $script:P.Id -and $script:P.Known -and ([datetime]::UtcNow - $script:P.Start).TotalSeconds -lt 15 -and [System.IO.File]::GetLastWriteTimeUtc($f) -lt $script:P.Start.AddSeconds(-2)) { return }
    $fs = New-Object System.IO.FileStream($f, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
  } catch { return }
  try {
    if ($fs.Length -lt $script:pos) { Reset-Log }
    $live = ($script:pos -gt 0)
    $todo = $fs.Length - $script:pos
    if ($todo -le 0) { return }
    [void]$fs.Seek($script:pos, [System.IO.SeekOrigin]::Begin)
    $buf = New-Object byte[] ([int][Math]::Min($todo, 64MB))
    $got = 0
    while ($got -lt $buf.Length) { $k = $fs.Read($buf, $got, $buf.Length - $got); if ($k -le 0) { break }; $got += $k }
    $script:pos += $got
    $lines = ($script:rest + $utf8.GetString($buf, 0, $got)).Split("`n")
    $script:rest = $lines[$lines.Count - 1]
    for ($i = 0; $i -lt $lines.Count - 1; $i++) { Read-LogLine $lines[$i] $live }
  } finally { $fs.Close() }
}

# ---------------------------------------------------------------- process, cards, CPU, benchmark
function Arg([string]$cmd, [string]$names) {
  if ($cmd -cmatch ('(?:^|\s)(?:' + $names + ')\s+(?:"([^"]+)"|(\S+))')) { if ($Matches[1]) { return $Matches[1] }; return $Matches[2] }
  return ''
}
# Start time (UTC) and CPU seconds. Get-Process does not give them for a server run as administrator: then Windows is asked directly.
function Proc-Times($x) {
  try { return @($x.StartTime.ToUniversalTime(), $x.TotalProcessorTime.TotalSeconds) } catch { }
  if ($onWindows -and $script:native) { try { $t = [LlamaLive.Proc]::Times($x.Id); if ($t) { return @([datetime]::FromFileTimeUtc([long]$t[0]), $t[1]) } } catch { } }
  return @($null, -1.0)
}
# The log written last, after the given time. The time is asked to the file: the one in the folder listing stands still while the log is
# open.
function Newest-Log([datetime]$after = [datetime]::MinValue) {
  $best = ''; $when = $after
  foreach ($f in @(Get-ChildItem -LiteralPath $LogDir -Filter 'llama-server*.log' -ErrorAction SilentlyContinue)) {
    try { $t = [System.IO.File]::GetLastWriteTimeUtc($f.FullName); if ($t -gt $when) { $when = $t; $best = $f.FullName } } catch { }
  }
  return $best
}
# The log of a server without a readable --log-file: only if written since it started. If the command line cannot be read at all, after
# 15 seconds the newest one is accepted.
function Own-Log($p) {
  if (-not $p.Known) { return (Newest-Log) }
  $l = Newest-Log $p.Start.AddSeconds(-2)
  if (-not $l -and -not $p.Cmd -and ([datetime]::UtcNow - $p.Start).TotalSeconds -gt 15) { $l = Newest-Log }
  return $l
}
function Reset-Log {
  $script:pos = 0L; $script:rest = ''; $script:S = New-State; $script:logNo++
  $p = $script:P
  if ($p.Id -eq 0) { return }
  $script:S.Offset = ($p.Start - [datetime]'2020-01-01').TotalSeconds
  # until the log tells them: model, drafter and context from the command line
  $script:S.Model = Leaf (Arg $p.Cmd '-m|--model'); $script:S.Draft = Leaf (Arg $p.Cmd '-md|--model-draft|--spec-draft-model')
  $n = 0; if ([int]::TryParse((Arg $p.Cmd '-c|--ctx-size'), [ref]$n)) { $script:S.Ctx = $n }
}
function Update-Process {
  $p = $script:P
  $all = @(Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue)
  $q = $null; $tm = @($null, -1.0)
  foreach ($x in $all) { $t = Proc-Times $x; if ($null -eq $q -or ($null -ne $t[0] -and ($null -eq $tm[0] -or $t[0] -gt $tm[0]))) { $q = $x; $tm = $t } }
  if ($null -eq $q) {
    if ($p.Id -ne 0) { $p.Id = 0; $p.Start = $null; $p.Cpu = 0.0; $p.Ram = 0.0 }
    if (-not $p.Log) {
      if ($LogFile) { $p.Log = $LogFile } else {
        $p.Log = Newest-Log
      }
    }
    return
  }
  $now = [datetime]::UtcNow
  if ($q.Id -ne $p.Id) {
    $cmd = ''
    if ($onWindows) { try { $cmd = [string](Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId=' + $q.Id) -ErrorAction Stop).CommandLine } catch { } }
    if (-not $cmd -and $onWindows -and $script:native) { try { $cmd = [LlamaLive.Proc]::Command($q.Id) } catch { } }
    if (-not $cmd) { try { $cmd = [string]$q.CommandLine } catch { } }
    $p.Id = $q.Id; $p.Cmd = $cmd; $p.CpuT = 0.0; $p.At = $null
    $p.Start = $tm[0]; $p.Known = ($null -ne $p.Start); if (-not $p.Known) { $p.Start = $now }
    $p.Port = Arg $cmd '--port'; if ($cmd -and -not $p.Port) { $p.Port = '8080' }
    $p.Ctk = Arg $cmd '-ctk|--cache-type-k'; $p.Ctv = Arg $cmd '-ctv|--cache-type-v'; $p.Ub = Arg $cmd '-ub|--ubatch-size'
    $p.Ngram = ((Arg $cmd '--spec-type') -match 'ngram')
    $log = $LogFile
    if (-not $log) { $log = Arg $cmd '--log-file' }
    $p.Follow = (-not $log)
    if ($log) { $p.Log = $log } else { $p.Log = Own-Log $p }
    $script:Bench = $null
    Reset-Log
  } elseif ($p.Follow) {
    # unreadable command line, or no --log-file: follow the log written last since the server started, even if it changes
    $log = Own-Log $p; if ($log -and $log -ne $p.Log) { $p.Log = $log; Reset-Log }
  }
  try {
    $t = $tm[1]
    if ($null -ne $p.At -and $t -ge 0) { $dt = ($now - $p.At).TotalSeconds; if ($dt -gt 0) { $p.Cpu = [Math]::Max(0.0, ($t - $p.CpuT) / $dt / [Environment]::ProcessorCount) } }
    $p.CpuT = $t; $p.At = $now; $p.Ram = $q.WorkingSet64 / 1GB
  } catch { }
}

$nvsmi = ''
if ($onWindows) { $nvsmi = Join-Path $env:SystemRoot 'System32\nvidia-smi.exe' }
if (-not $nvsmi -or -not (Test-Path -LiteralPath $nvsmi)) { $c = Get-Command nvidia-smi -ErrorAction SilentlyContinue; if ($c) { $nvsmi = $c.Source } else { $nvsmi = '' } }
# Memory bus width of every card, from the driver (NVML); 0 if unknown.
$script:bus = @(); $script:gpuMiss = 0
function Bus-Widths($gs) {
  $w = @($gs | ForEach-Object { 0 })
  if ($script:native) { try { $w = @([LlamaLive.Nvml]::BusWidths(@($gs).Count)) } catch { } }
  return , $w
}
# One entry per NVIDIA card, in nvidia-smi order.
function Update-Gpu {
  if (-not $nvsmi) { return }
  $script:gpuMiss++
  try {
    $r = @(& $nvsmi '--query-gpu=name,memory.used,memory.total,utilization.gpu,temperature.gpu,power.draw,power.limit,clocks.sm,fan.speed,clocks.mem' '--format=csv,noheader,nounits' 2>$null)
    if ($r.Count -eq 0) { return }
    $all = @()
    foreach ($row in $r) {
      $f = @(([string]$row).Split(',') | ForEach-Object { $_.Trim() })
      if ($f.Count -lt 10) { continue }
      $v = @()
      for ($i = 1; $i -lt $f.Count; $i++) { $d = 0.0; if ([double]::TryParse($f[$i], [System.Globalization.NumberStyles]::Float, $inv, [ref]$d)) { $v += $d } else { $v += -1.0 } }
      $all += @{ Name = ($f[0] -replace '^NVIDIA ', '' -replace '^GeForce ', ''); Used = $v[0]; Total = $v[1]; Load = $v[2]; Temp = $v[3]; Pow = $v[4]; Lim = $v[5]; Clk = $v[6]; Fan = $v[7]; MemClk = $v[8]; Bw = -1.0 }
    }
    if ($all.Count -gt 0) {
      if (@($script:bus).Count -ne $all.Count) { $script:bus = Bus-Widths $all }
      # nvidia-smi clock x 2 (data on both edges) x bus width: 10501 MHz and 192 bit = 504 GB/s
      for ($i = 0; $i -lt $all.Count; $i++) {
        $b = $script:bus[$i]; if ($b -le 0) { continue }
        if ($all[$i].MemClk -gt 0) { $all[$i].Bw = $all[$i].MemClk * 2 * $b / 8000 }
      }
      $script:gpuTick++; $script:gpuMiss = 0; $script:Gpu = $all; Order-Cards
    }
  } catch { }
  # no answer from nvidia-smi 5 times in a row (about 10 seconds): stale values are no longer shown
  if ($script:gpuMiss -ge 5 -and @($script:Gpu).Count) { $script:Gpu = @(); $script:cards = @(); $script:gpuTick++ }
}
function Update-Ram {
  if (-not $onWindows) { return }
  try {
    $o = Get-CimInstance -ClassName Win32_OperatingSystem -Property TotalVisibleMemorySize, FreePhysicalMemory -ErrorAction Stop
    $script:sysRam = @{ Total = $o.TotalVisibleMemorySize / 1MB; Used = ($o.TotalVisibleMemorySize - $o.FreePhysicalMemory) / 1MB }
  } catch { }
}
# CPU: fixed data once, load and sensors every 2 seconds.
$script:Cpu = $null; $script:cpuTick = 0; $script:wmiNext = [datetime]::MinValue
function Read-Cpu {
  $c = @{ Name = 'CPU'; L1 = 0; L2 = 0; L3 = 0; Bw = -1.0; Load = -1.0; Temp = -1.0; Pow = -1.0; Source = '' }
  if ($onWindows) {
    try {
      $x = [string](Get-ItemProperty -LiteralPath 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -ErrorAction Stop).ProcessorNameString
      $c.Name = ($x -replace '\((R|TM|tm)\)', '' -replace '^\s*(AMD|Intel)\s+', '' -replace '\s+\d+-Core Processor.*$', '' -replace '\s+(CPU\s*)?@.*$', '' -replace '\s+', ' ').Trim()
    } catch { }
    try {
      foreach ($k in @(Get-CimInstance -ClassName Win32_CacheMemory -Property Level, InstalledSize -ErrorAction Stop)) {
        switch ([int]$k.Level) { 3 { $c.L1 += $k.InstalledSize } 4 { $c.L2 += $k.InstalledSize } 5 { $c.L3 += $k.InstalledSize } }
      }
    } catch { }
    if ($c.L3 -eq 0) { try { $k = @(Get-CimInstance -ClassName Win32_Processor -Property L2CacheSize, L3CacheSize -ErrorAction Stop)[0]; $c.L2 = $k.L2CacheSize; $c.L3 = $k.L3CacheSize } catch { } }
    # RAM: million transfers per second x 8 bytes x channels, 3200 x 8 x 2 = 51.2 GB/s. The channels are counted from the slot names.
    try {
      $sp = 0; $ch = @{}; $n = 0
      foreach ($k in @(Get-CimInstance -ClassName Win32_PhysicalMemory -Property ConfiguredClockSpeed, Speed, BankLabel, DeviceLocator, SMBIOSMemoryType -ErrorAction Stop)) {
        $n++; $v = [int]$k.ConfiguredClockSpeed; if ($v -le 0) { $v = [int]$k.Speed }
        if ($v -gt 0 -and (($k.SMBIOSMemoryType -eq 26 -and $v -lt 1866) -or ($k.SMBIOSMemoryType -eq 34 -and $v -lt 3200))) { $v *= 2 }   # some BIOSes report MHz
        if ($v -gt 0 -and ($sp -eq 0 -or $v -lt $sp)) { $sp = $v }
        if (([string]$k.BankLabel + ' ' + [string]$k.DeviceLocator) -match '(?:CHANNEL|DIMM)[\s_-]*([A-H])') { $ch[$Matches[1].ToUpper()] = 1 }
      }
      $m = $ch.Count; if ($m -eq 0) { $m = [Math]::Min(2, $n) }
      if ($sp -gt 0 -and $m -gt 0) { $c.Bw = $sp * 8 * $m / 1000 }
    } catch { }
    if ($script:native) { try { [LlamaLive.Sensors]::WebPort = $SensorPort; [LlamaLive.Sensors]::Start(); [void][LlamaLive.Cpu]::Load() } catch { } }
  }
  $script:Cpu = $c
}
function Update-Cpu {
  if ($null -eq $script:Cpu) { Read-Cpu; $script:cpuTick++; return }
  $c = $script:Cpu; if (-not $onWindows) { return }
  if ($script:native) {
    try { $c.Load = [LlamaLive.Cpu]::Load() } catch { }
    try { $r = [LlamaLive.Sensors]::Get(); $c.Temp = $r[0]; $c.Pow = $r[1]; $c.Source = $r[2] } catch { }
  }
  # last resort: the LibreHardwareMonitor versions that publish their sensors through WMI, with nothing to turn on
  if ($c.Temp -lt 0 -and $c.Pow -lt 0 -and [datetime]::UtcNow -ge $script:wmiNext) {
    $script:wmiNext = [datetime]::UtcNow.AddSeconds(30)
    try {
      foreach ($k in @(Get-CimInstance -Namespace 'root/LibreHardwareMonitor' -ClassName Sensor -Filter "SensorType='Temperature' OR SensorType='Power'" -OperationTimeoutSec 2 -ErrorAction Stop)) {
        if ($k.Identifier -notmatch 'cpu') { continue }
        if ($k.SensorType -eq 'Temperature' -and ($k.Name -match 'Tctl|^CPU Package$' -or $k.Identifier -match '^/amdcpu/\d+/temperature/2$')) { $c.Temp = [double]$k.Value }
        if ($k.SensorType -eq 'Power' -and ($k.Name -match '^(CPU )?Package$' -or $k.Identifier -match '^/amdcpu/\d+/power/0$')) { $c.Pow = [double]$k.Value }
      }
      if ($c.Temp -ge 0 -or $c.Pow -ge 0) { $c.Source = 'LibreHardwareMonitor'; $script:wmiNext = [datetime]::MinValue }
    } catch { }
  }
  $script:cpuTick++
}

$rxTest = New-Object regex '(?m)^=====\[TEST\] .*? \| (\S+) \| .*?tokens: (\d+) \|.*?finish: (\w+) \| .*?seconds: (\d+)'
function Read-Bench([string]$path) {
  try {
    $fs = New-Object System.IO.FileStream($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    try { $sr = New-Object System.IO.StreamReader($fs, $utf8); $txt = $sr.ReadToEnd() } finally { $fs.Close() }
    return $rxTest.Matches($txt)
  } catch { return $null }
}
# Current run: the newest Code-test-<total>-<name>.txt file, if written after the server started.
function Update-Bench {
  if (-not $BenchDir) { return }
  $p = $script:P
  if ($p.Id -eq 0 -and $null -eq $script:Bench) { return }
  $l = @(Get-ChildItem -LiteralPath $BenchDir -Filter 'Code-test-*.txt' -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)
  if ($l.Count -eq 0 -or ($p.Start -and $l[0].LastWriteTimeUtc -lt $p.Start)) { return }
  $f = $l[0]
  if ($script:Bench -and $script:Bench.File -eq $f.FullName -and $script:Bench.Len -eq $f.Length) { return }
  if ($f.Name -notmatch '^Code-test-(\d+)-(.+)\.txt$') { return }
  $total = [int]$Matches[1]; $name = $Matches[2]
  $ms = Read-Bench $f.FullName
  if ($null -eq $ms) { return }
  $done = @{}; $sec = 0.0; $cut = 0; $last = $null
  foreach ($m in $ms) {
    $done[$m.Groups[1].Value] = [double]$m.Groups[4].Value; $sec += [double]$m.Groups[4].Value
    if ($m.Groups[3].Value -ne 'stop') { $cut++ }
    $last = $m
  }
  # times of a run already completed: when the hard questions come last, the plain average would get the estimate wrong.
  # The run with the most similar name is chosen and, if equal, the most recent.
  if ($null -eq $script:refTimes -or $script:refFor -ne $name) {
    $script:refTimes = @{}; $script:refFor = $name; $like = -1
    foreach ($o in $l) {
      if ($o.FullName -eq $f.FullName -or $o.Name -notmatch ('^Code-test-' + $total + '-(.+)\.txt$')) { continue }
      $other = $Matches[1]; $k = 0
      while ($k -lt $other.Length -and $k -lt $name.Length -and $other[$k] -eq $name[$k]) { $k++ }
      if ($k -le $like) { continue }
      $rm = Read-Bench $o.FullName
      if ($null -ne $rm -and $rm.Count -ge $total) { $like = $k; $script:refTimes = @{}; foreach ($m in $rm) { $script:refTimes[$m.Groups[1].Value] = [double]$m.Groups[4].Value } }
    }
  }
  $eta = -1.0
  if ($done.Count -gt 0 -and $done.Count -lt $total) {
    $refDone = 0.0; $refLeft = 0.0; $known = 0
    foreach ($k in $script:refTimes.Keys) { if ($done.ContainsKey($k)) { $refDone += $script:refTimes[$k]; $known++ } else { $refLeft += $script:refTimes[$k] } }
    if ($refDone -gt 0 -and $known -eq $done.Count) { $eta = $refLeft * $sec / $refDone } else { $eta = $sec / $done.Count * ($total - $done.Count) }
  }
  $script:Bench = @{ File = $f.FullName; Len = $f.Length; Name = $name; Total = $total; Done = $done.Count; Sec = $sec; Cut = $cut; Eta = $eta; At = [datetime]::UtcNow
    LastId = ''; LastTok = 0; LastSec = 0 }
  if ($last) { $script:Bench.LastId = $last.Groups[1].Value; $script:Bench.LastTok = [int]$last.Groups[2].Value; $script:Bench.LastSec = [int]$last.Groups[4].Value }
}

# ---------------------------------------------------------------- panels
function Status-Info {
  $s = $script:S
  if ($script:P.Id -eq 0) { return @('OFFLINE', $cRed) }
  if (-not $script:P.Log) { return @('RUNNING, NO LOG', $cAmber) }
  switch ($s.Status) {
    'GENERATING' { return @('GENERATING', $cGreen) }
    'READING' { if ($s.PromptKnown) { return @('READING PROMPT', $cAmber) }; return @('NEW REQUEST', $cAmber) }
    'IDLE' { return @('IDLE', $cBlue) }
    default { return @('LOADING', $cViolet) }
  }
}
# Tokens and milliseconds of the answer being written, so that a long one counts in the average before it ends.
function Live-Part { $s = $script:S; if ($script:P.Id -and $s.Status -eq 'GENERATING' -and $s.Gen -gt 0 -and $s.Tg -gt 0) { return @($s.Gen, ($s.Gen / $s.Tg * 1000)) }; return @(0, 0.0) }
function Avg-Speed { $s = $script:S; $x = Live-Part; $ms = $s.MsOut + $x[1]; if ($ms -gt 0) { return (($s.TokOut + $x[0]) / $ms * 1000) }; return 0.0 }

function Speed-Panel([int]$w, [int]$extra) {
  $s = $script:S; $in = $w - 4; $st = (Status-Info)[0]
  $txt = '--.-'; $mode = $cLine; $v = 0.0; $title = 'WRITING SPEED'
  if ($st -eq 'GENERATING' -and $s.Now -gt 0) { $v = $s.Now; $mode = 'v' }
  elseif ($st -eq 'READING PROMPT') { $v = $s.ReadTps; $mode = $cAmber; $title = 'READING SPEED' }
  elseif (($st -eq 'IDLE' -or $st -eq 'NEW REQUEST') -and $s.Now -gt 0) { $v = $s.Now; $mode = $cLine }
  if ($v -gt 0) { if ($v -ge 1000) { $txt = Num $v 'F0' } else { $txt = Num $v 'F1' } }
  $bw = Big-Width $txt
  if ($bw -gt $in) { $txt = Num $v 'F0'; $bw = Big-Width $txt }
  $big = Big-Text $txt $mode
  $rows = @()
  for ($i = 0; $i -lt 5; $i++) {
    $rows += Line $in @($bw, $big[$i]) $null
  }
  $avg = Avg-Speed
  $scale = [Math]::Max(120, [Math]::Ceiling($s.Peak / 40) * 40)
  $g = 0.0; if ($title -eq 'WRITING SPEED' -and $v -gt 0) { $g = $v / $scale }
  $rows += Line $in @($in, (Meter $g $in $script:G)) $null
  $rows += Line $in @($cDim, 'low ', $cText, (Num $s.Low 'F0'), $cDim, '   avg ', $cText, (Num $avg 'F1'), $cDim, '   peak ', $cText, (Num $s.Peak 'F0')) $null
  if ($extra -gt 0) {
    $edges = @(0, 40, 60, 80, 100, 140, 100000); $names = @('  0-40 ', ' 40-60 ', ' 60-80 ', ' 80-100', '100-140', '  140+ ')
    $cnt = New-Object int[] 6; $n = $s.Samples.Count
    if ($extra -ge 7 -and $n -gt 0) {
      foreach ($x in $s.Samples) { for ($i = 5; $i -ge 0; $i--) { if ($x -ge $edges[$i]) { $cnt[$i]++; break } } }
      if ($extra -ge 8) { $rows += Line $in @($cDim, ' ') $null }
      $rows += Line $in @($cDim, 'Time spent at each speed') $null
      $big = ($cnt | Measure-Object -Maximum).Maximum
      for ($i = 5; $i -ge 0; $i--) { $rows += Line $in @($cDim, ($names[$i] + '  '), ($in - 14), (Slim ($cnt[$i] / $big) ($in - 14) $script:G)) @($cText, (Num ($cnt[$i] * 100 / $n) 'F0'), $cDim, '%') }
    }
    while ($rows.Count -lt 7 + $extra) { $rows += Line $in @($cDim, ' ') $null }
  }
  return (Panel $title $w $rows 'tok/s' '')
}

function Chart-Panel([int]$w, [int]$h) {
  $s = $script:S; $in = $w - 4
  $rows = Area-Chart $s.Samples $in $h (Avg-Speed)
  $n = [Math]::Min($in - 6, $s.Samples.Count)
  $note = 'tok/s, last 3 s'
  $foot = ''
  if ($n -gt 1) { $foot = ('{0} samples, about {1} of writing' -f $n, (Clock ($n * 3))) }
  return (Panel 'THROUGHPUT' $w $rows $note $foot)
}

function Request-Panel([int]$w) {
  $s = $script:S; $in = $w - 4; $si = Status-Info
  $busy = ($si[0] -eq 'GENERATING' -or $si[0] -eq 'READING PROMPT' -or $si[0] -eq 'NEW REQUEST')
  $el = 0.0
  if ($busy -and $null -ne $s.Offset) { $el = ($script:now - [datetime]'2020-01-01').TotalSeconds - $s.Offset - $s.LaunchRel }
  elseif ($s.Recent.Count -gt 0) { $el = $s.Recent[0].Sec }
  $head = 'last request'; if ($busy) { $head = 'task ' + $s.Task } elseif ($si[0] -eq 'RUNNING, NO LOG') { $head = 'unknown: no log file' } elseif ($s.Reqs -eq 0) { $head = 'waiting for a request' }
  $rows = @()
  $rows += Line $in @($si[1], ($dot + ' '), $cText, $head) @($cText, (Clock $el))
  $pt = '-'; if ($s.PromptTotal -gt 0) { $pt = Num $s.PromptTotal 'N0'; if ($busy -and -not $s.PromptKnown) { $pt = '~' + $pt } }
  $rd = ''; if ($s.ReadTps -gt 0) { $rd = (Num $s.ReadTps 'N0') + ' t/s' }
  $rows += Line $in @($cDim, 'Prompt   ', $cText, $pt) @($cDim, $rd)
  $av = ''; if ($s.Tg -gt 0) { $av = 'avg ' + (Num $s.Tg 'F1') }
  $rows += Line $in @($cDim, 'Output   ', $bold, '', $cText, (Num $s.Gen 'N0'), $thin, '') @($cDim, $av)
  $mw = $in - 14
  if ($si[0] -eq 'READING PROMPT') {
    $rows += Line $in @($cDim, 'Reading  ', $mw, (Slim $s.PromptFrac $mw $script:G)) @($cText, (Num ($s.PromptFrac * 100) 'F0'), $cDim, '%')
  } else { $rows += Line $in @($cDim, ' ') $null }
  $use = 0; if ($s.Ctx -gt 0) { $use = ($s.PromptTotal + $s.Gen) / [double]$s.Ctx }
  $rows += Line $in @($cDim, 'Context  ', $mw, (Slim $use $mw $heat)) @($cText, (Num ($use * 100) 'F0'), $cDim, '%')
  $nt = ''; if ($s.Ctx -gt 0) { $nt = (Num ($s.Ctx / 1024) 'F0') + 'K window' }
  return (Panel 'REQUEST' $w $rows $nt '')
}

function Draft-Panel([int]$w) {
  $s = $script:S; $in = $w - 4; $rows = @()
  if ($s.DrGen -eq 0) {
    $t = 'waiting for the first answer'; if (-not $s.Draft -and $s.Loaded -and -not $script:P.Ngram) { $t = 'no draft model loaded' }
    $rows += Line $in @($cDim, $t) $null
    for ($i = 0; $i -lt 4; $i++) { $rows += Line $in @($cDim, ' ') $null }
    return (Panel 'DRAFTER' $w $rows '' '')
  }
  $mw = $in - 17
  $tot = $s.DrAcc / [double]$s.DrGen
  $rows += Line $in @($cDim, 'Last hit   ', $mw, (Slim $s.LastAcc $mw $script:G)) @($cText, (Num ($s.LastAcc * 100) 'F1'), $cDim, '%')
  $rows += Line $in @($cDim, 'Session    ', $mw, (Slim $tot $mw $script:G)) @($cText, (Num ($tot * 100) 'F1'), $cDim, '%')
  $share = 0.0; if ($s.TokOut -gt 0) { $share = [Math]::Min(1.0, $s.DrAcc / [double]$s.TokOut) }
  $rows += Line $in @($cDim, 'From draft ', $mw, (Slim $share $mw $script:G)) @($cText, (Num ($share * 100) 'F1'), $cDim, '%')
  $u = ' tokens'; if ($in -lt 30) { $u = '' }
  $rows += Line $in @($cDim, 'Mean accepted run ', $cText, (Num $s.LastMean 'F2'), $cDim, $u) $null
  $k = [Math]::Min($in - 8, $s.Accs.Count); $sb = New-Object System.Text.StringBuilder; $am = 0.01
  for ($i = $s.Accs.Count - $k; $i -lt $s.Accs.Count; $i++) { if ($s.Accs[$i] -gt $am) { $am = $s.Accs[$i] } }
  for ($i = $s.Accs.Count - $k; $i -lt $s.Accs.Count; $i++) { $a = $s.Accs[$i] / $am; [void]$sb.Append($script:G[[int]($a * 100)]).Append($eighthsV[[int][Math]::Max(1, [Math]::Round($a * 8))]) }
  $rows += Line $in @($cDim, 'History ', $k, $sb.ToString()) $null
  $nt = ''; if ($s.DraftMax -gt 0) { $nt = 'max ' + $s.DraftMax; if ($script:P.Ngram) { $nt += ' + n-gram' } }
  return (Panel 'DRAFTER' $w $rows $nt '')
}

function Session-Panel([int]$w) {
  $s = $script:S; $in = $w - 4; $rows = @(); $avg = Avg-Speed
  $cmp = @($cDim, '')
  if ($Reference -gt 0 -and $avg -gt 0) {
    $d = ($avg / $Reference - 1) * 100
    if ($d -ge 0) { $cmp = @($cGreen, ($up + ' +' + (Num $d 'F1') + '%')) } else { $cmp = @($cRed, ($down + ' ' + (Num $d 'F1') + '%')) }
  }
  $rows += Line $in @($cDim, 'Average   ', $bold, '', $cText, (Num $avg 'F1'), $thin, '', $cDim, ' tok/s') $cmp
  $rows += Line $in @($cDim, 'Answers   ', $cText, (Num $s.Reqs 'N0')) $null
  $rows += Line $in @($cDim, 'Written   ', $cText, (Num ($s.TokOut + (Live-Part)[0]) 'N0'), $cDim, ' tok') $null
  $rt = ''; if ($s.MsIn -gt 0) { $rt = (Num ($s.TokIn / $s.MsIn * 1000) 'N0') + ' t/s' }
  $rows += Line $in @($cDim, 'Read      ', $cText, (Num $s.TokIn 'N0'), $cDim, ' tok') @($cDim, $rt)
  $rows += Line $in @($cDim, 'Longest   ', $cText, (Num $s.Longest 'N0'), $cDim, ' tok') $null
  $nt = ''; if ($Reference -gt 0) { $nt = 'vs ' + (Num $Reference 'F1') }
  return (Panel 'SESSION' $w $rows $nt '')
}

# Value and unit with their colours, for the right side of a row; n/a if the value is unknown.
function Val([double]$v, [string]$unit) { if ($v -lt 0) { return @($cDim, 'n/a') }; return @($cText, (Num $v 'F0'), $cDim, $unit) }
function Opt([double]$v, [string]$unit) { if ($v -lt 0) { return 'n/a' }; return ((Num $v 'F0') + $unit) }
function Fill([string[]]$rows, [int]$n, [int]$in) {
  $out = @($rows)
  while ($out.Count -lt $n) { $out += Line $in @($cDim, ' ') $null }
  return , $out
}
# Inner rows needed to show every card in full.
function Gpu-Need { $n = @($script:Gpu).Count; if ($n -ge 2) { return ($n * 4 + 1) }; return 6 }
function Bus-Row($g, [int]$in) {
  if ($g.Bw -le 0) { return (Line $in @($cDim, 'Memory bandwidth') @($cText, 'n/a')) }
  return (Line $in @($cDim, 'Memory bandwidth') @($cText, (Num $g.Bw 'F0'), $cDim, ' GB/s'))
}
function Gpu-Multi([int]$w, [int]$h) {
  $in = $w - 4; $rows = @(); $gs = @($script:Gpu); $n = $gs.Count
  $used = 0.0; $tot = 0.0; $pow = 0.0
  foreach ($g in $gs) {
    $used += $g.Used; $tot += $g.Total; if ($g.Pow -gt 0) { $pow += $g.Pow }
    $vf = 0.0; if ($g.Total -gt 0) { $vf = $g.Used / $g.Total }
    $mem = (Num ($g.Used / 1024) 'F1') + '/' + (Num ($g.Total / 1024) 'F0')
    $tc = $cGreen; if ($g.Temp -ge 80) { $tc = $cRed } elseif ($g.Temp -ge 65) { $tc = $cAmber }
    $stat = @($tc, (Opt $g.Temp ' C').PadLeft(5), $cDim, (Opt $g.Pow ' W').PadLeft(7))
    if ($h -ge $n * 3 + 1) {
      $mw = $in - 18; $wide = ($h -ge $n * 4 + 1)
      $rows += Line $in @($bold, '', $cText, (Short $g.Name ($in - 13)), $thin, '') $stat
      $rows += Line $in @($cDim, 'VRAM   ', $mw, (Slim $vf $mw $script:G)) @($cText, $mem, $cDim, ' GB')
      $rows += Line $in @($cDim, 'Load   ', $mw, (Slim ($g.Load / 100) $mw $script:G)) (Val $g.Load ' %')
      if ($wide) { $rows += Bus-Row $g $in }
    } elseif ($h -ge $n * 2) {
      $b1 = [int][Math]::Ceiling(($in - 25) / 2); $b2 = $in - 25 - $b1
      $rows += Line $in @($bold, '', $cText, (Short $g.Name ($in - 13)), $thin, '') $stat
      $rows += Line $in @($cDim, 'VRAM ', $b1, (Slim $vf $b1 $script:G), $cText, $mem.PadLeft(8), $cDim, 'G Load ', $b2, (Slim ($g.Load / 100) $b2 $script:G)) (Val $g.Load '%')
    } else {
      $nm = [Math]::Max(8, $in - 26)
      $rows += Line $in @($cText, (Short $g.Name $nm).PadRight($nm), $cDim, $mem.PadLeft(9), $cDim, 'G') @($cText, (Opt $g.Load '%').PadLeft(5), $tc, (Opt $g.Temp ' C').PadLeft(6))
    }
  }
  if ($rows.Count -lt $h) {
    $lab = 'Total  '; if ($in -lt 33) { $lab = '' }
    $rows += Line $in @($cDim, $lab, $cText, (Num ($used / 1024) 'F1'), $cDim, ('/' + (Num ($tot / 1024) 'F0') + ' GB  free '), $cText, (Num (($tot - $used) / 1024) 'F1')) @($cText, (Num $pow 'F0'), $cDim, ' W')
  }
  return (Panel 'GPUs' $w (Fill @($rows | Select-Object -First $h) $h $in) ([string]$n + ' cards') '')
}

function Gpu-Panel([int]$w, [int]$h) {
  if (@($script:Gpu).Count -ge 2) { return (Gpu-Multi $w $h) }
  $g = $null; if (@($script:Gpu).Count -eq 1) { $g = @($script:Gpu)[0] }
  $in = $w - 4; $rows = @()
  if ($null -eq $g) {
    $rows += Line $in @($cDim, 'nvidia-smi not available') $null
    return (Panel 'GPU' $w (Fill $rows $h $in) '' '')
  }
  $mw = $in - 18
  $vf = 0.0; if ($g.Total -gt 0) { $vf = $g.Used / $g.Total }
  $rows += Line $in @($cDim, 'VRAM   ', $mw, (Slim $vf $mw $script:G)) @($cText, (Num ($g.Used / 1024) 'F1'), $cDim, ('/' + (Num ($g.Total / 1024) 'F0') + ' GB'))
  $rows += Line $in @($cDim, 'Load   ', $mw, (Slim ($g.Load / 100) $mw $script:G)) (Val $g.Load ' %')
  $tf = ($g.Temp - 30) / 60
  $rows += Line $in @($cDim, 'Temp   ', $mw, (Slim $tf $mw $heat)) (Val $g.Temp ' C')
  $pf = 0.0; if ($g.Lim -gt 0) { $pf = $g.Pow / $g.Lim }
  $rows += Line $in @($cDim, 'Power  ', $mw, (Slim $pf $mw $heat)) (Val $g.Pow ' W')
  $fan = 'n/a'; if ($g.Fan -ge 0) { $fan = (Num $g.Fan 'F0') + '%' }
  $l = @($cDim, 'Free ', $cText, (Num ($g.Total - $g.Used) 'N0'), $cDim, ' MiB'); if ($in -ge 32) { $l += @($cDim, '  Fan ', $cText, $fan) }
  $rows += Line $in $l (Val $g.Clk ' MHz')
  if ($h -ge 6) { $rows += Bus-Row $g $in }
  return (Panel 'GPU' $w (Fill $rows $h $in) $g.Name '')
}

# ---- model placement
$cGrey = Fg 118 126 160; $cPink = Fg 255 128 190
function Part-Color([string]$k) {
  switch ($k) { 'layers' { return $script:cLayer } 'output' { return $cPink } 'drafter' { return $cAmber } 'images' { return $cViolet } 'cache' { return $cGreen } 'table' { return $cBlue } 'free' { return $script:cGrid } default { return $cGrey } }
}
# Segmented bar: every part in its colour, the rest of the bar is free memory. $most is the VRAM of the largest card: it takes the full
# width and the others are shorter, so that a GB has the same length on all of them.
function Stack([object[]]$parts, [double]$total, [double]$most, [int]$width) {
  $w = $width; if ($most -gt 0) { $w = [int][Math]::Round($total / $most * $width) }
  $sb = New-Object System.Text.StringBuilder; $sum = 0.0; $at = 0
  if ($total -gt 0) {
    foreach ($p in $parts) {
      $sum += $p.MiB; $to = [int][Math]::Min($w, [Math]::Round($sum / $most * $width)); if ($to -eq $at -and $p.MiB -gt 0 -and $at -lt $w) { $to++ }
      if ($to -gt $at) { [void]$sb.Append((Part-Color $p.Kind)).Append($slimChar * ($to - $at)); $at = $to }
    }
  }
  if ($at -lt $w) { [void]$sb.Append($script:cGrid).Append($slimChar * ($w - $at)) }
  return $sb.Append(' ' * ($width - $w)).ToString()
}
function Legend([object[]]$parts) {
  $o = @()
  foreach ($p in $parts) { if ($o.Count) { $o += @($cDim, '   ') }; $o += @((Part-Color $p.Kind), ($slimChar + ' '), $cText, $p.Text, $cDim, (' ' + (Num ($p.MiB / 1024) 'F1'))) }
  return , $o
}
function Text-Width([object[]]$seg) { $n = 0; for ($i = 1; $i -lt $seg.Count; $i += 2) { $n += ([string]$seg[$i]).Length }; return $n }
# Legends that are too long lose the measured entries first, then the details in brackets.
function Fit-Legend([object[]]$parts, [int]$w) {
  $l = Legend $parts
  if ((Text-Width $l) -gt $w) { $parts = @($parts | Where-Object { $_.Kind -ne 'free' }); $l = Legend $parts }
  if ((Text-Width $l) -gt $w) { $parts = @($parts | Where-Object { $_.Kind -ne 'rest' }); $l = Legend $parts }
  if ((Text-Width $l) -gt $w) { $parts = @($parts | ForEach-Object { @{ Kind = $_.Kind; Text = ($_.Text -replace ' \([^)]*\)', '' -replace ', experts.*$', ''); MiB = $_.MiB } }); $l = Legend $parts }
  return , $l
}
# Parts of a card (nvidia-smi index), with the expert cache and the measured rest.
function Card-Parts([int]$card) {
  $pl = $script:Plan; $parts = @()
  foreach ($k in $pl.Dev.Keys) {
    if ((Card-Of $k) -ne $card) { continue }
    $parts += $pl.Dev[$k]
    $mib = $script:S.MoeCache; if ($mib -le 0) { $mib = $pl.CacheMiB }
    if ($mib -gt 0 -and $pl.Share.ContainsKey($k)) { $parts += @{ Kind = 'cache'; Text = 'expert cache'; MiB = $mib * $pl.Share[$k] } }
  }
  $parts = @($parts | Where-Object { $null -ne $_ })
  $sum = 0.0; foreach ($x in $parts) { $sum += $x.MiB }
  $g = @($script:Gpu)[$card]
  if ($g.Used - $sum -ge 52) { $nm = 'other programs'; if ($parts.Count) { $nm = 'context & other' }; $parts += @{ Kind = 'rest'; Text = $nm; MiB = $g.Used - $sum } }
  return , $parts
}
function Place-Rows([bool]$full) { $n = @($script:Gpu).Count; if ($full) { return (2 * $n + 3) }; return ($n + 2) }
function Place-Panel([int]$w, [bool]$full) {
  $pl = $script:Plan; $in = $w - 4; $rows = @(); $gs = @($script:Gpu); $nw = 0; $most = 0.0
  foreach ($g in $gs) { if ($g.Total -gt $most) { $most = $g.Total }; if ($g.Name.Length -gt $nw) { $nw = $g.Name.Length } }
  for ($i = 0; $i -lt $gs.Count; $i++) {
    $g = $gs[$i]; $parts = Card-Parts $i
    $bw = ''; if ($g.Bw -gt 0) { $bw = (Num $g.Bw 'F0') + ' GB/s' }
    if ($full) {
      $mem = (Num ($g.Used / 1024) 'F1') + '/' + (Num ($g.Total / 1024) 'F0')
      $mw = $in - $nw - 2 - 10 - 13
      $rows += Line $in @($bold, '', $cText, $g.Name.PadRight($nw + 2), $thin, '', $cDim, $bw.PadRight(10), $mw, (Stack $parts $g.Total $most $mw)) @($cText, $mem, $cDim, ' GB')
      $lg = Fit-Legend ($parts + @(@{ Kind = 'free'; Text = 'free'; MiB = $g.Total - $g.Used })) ($in - 2)
      $rows += Line $in (@($cDim, '  ') + $lg) $null
    } else { $rows += Line $in (@($cText, $g.Name.PadRight($nw + 2), $cDim, $bw.PadRight(10)) + (Fit-Legend $parts ($in - $nw - 12))) $null }
  }
  if ($full) {
    $lg = @($cDim, 'nothing'); if (@($pl.Ram).Count) { $lg = Fit-Legend $pl.Ram ($in - 14) }
    $rows += Line $in (@($cText, 'In system RAM ') + $lg) $null
  }
  $nt = ('{0} layers + output' -f $pl.Layers); if ($pl.Approx) { $nt += ', automatic split: estimate' } elseif ($pl.Low) { $nt += ', VRAM in use is less than the weights' }
  if ($pl.Mode -eq 'row' -or $pl.Mode -eq 'tensor') { $nt = 'every layer is shared by all cards: values not reliable' }
  $ft = ''; if ($full) { $ft = 'GB; weights from the model files, context & other = measured VRAM minus the rest' }
  return (Panel 'MODEL PLACEMENT' $w $rows $nt $ft)
}

function Size-Text([double]$kb) { if ($kb -ge 1024) { return ((Num ($kb / 1024) 'F0') + ' MB') }; return ((Num $kb 'F0') + ' KB') }
# First row and CPU readings as in the GPU panel; short windows keep the most important rows.
function System-Panel([int]$w, [int]$h) {
  $p = $script:P; $in = $w - 4; $mw = $in - 18; $c = $script:Cpu; $r = $script:sysRam
  $tc = $cGreen; if ($c.Temp -ge 85) { $tc = $cRed } elseif ($c.Temp -ge 70) { $tc = $cAmber }; if ($c.Temp -lt 0) { $tc = $cDim }
  # options not given to the server: the defaults of llama.cpp apply
  $kv = '-'; $ub = '-'
  if ($p.Cmd) {
    $kv = 'default'; if ($p.Ctk -or $p.Ctv) { $x = $p.Ctk; $y = $p.Ctv; if (-not $x) { $x = 'default' }; if (-not $y) { $y = 'default' }; $kv = $x + ' / ' + $y }
    $ub = 'default'; if ($p.Ub) { $ub = $p.Ub } elseif ($script:S.Ub) { $ub = $script:S.Ub }
  }
  $q = @{}
  $q.name = Line $in @($bold, '', $cText, (Short $c.Name ($in - 13)), $thin, '') @($tc, (Opt $c.Temp ' C').PadLeft(5), $cDim, (Opt $c.Pow ' W').PadLeft(7))
  $q.load = Line $in @($cDim, 'Load   ', $mw, (Slim ([Math]::Max(0.0, $c.Load)) $mw $script:G)) (Val ($c.Load * 100) ' %')
  $t = ''; foreach ($k in @('L1', 'L2', 'L3')) { if ($c[$k] -gt 0) { $t += '  ' + $k + ' ' + (Size-Text $c[$k]) } }
  if ($t.Length + 5 -gt $in) { $t = $t -replace '^  L1 \S+ \S+', '' }
  if (-not $t) { $t = 'n/a' }
  $lab = 'Caches'; if ($t -notmatch 'L\d.*L\d') { $lab = 'Cache' }
  $q.cache = Line $in @($cDim, $lab) @($cText, $t.Trim())
  $q.bw = Line $in @($cDim, 'Memory bandwidth') @($cText, 'n/a')
  if ($c.Bw -gt 0) { $q.bw = Line $in @($cDim, 'Memory bandwidth') @($cText, (Num $c.Bw 'F0'), $cDim, ' GB/s') }
  $q.ram = Line $in @($cDim, 'RAM    n/a') $null
  if ($r) { $q.ram = Line $in @($cDim, 'RAM    ', $mw, (Slim ($r.Used / $r.Total) $mw $script:G)) @($cText, (Num $r.Used 'F0'), $cDim, ('/' + (Num $r.Total 'F0') + ' GB')) }
  $q.srvcpu = Line $in @($cDim, 'Server load') @($cText, (Num ($p.Cpu * 100) 'F0'), $cDim, ' %')
  $q.srvram = Line $in @($cDim, 'Server memory') @($cText, (Num $p.Ram 'F1'), $cDim, ' GB')
  $q.kv = Line $in @($cDim, 'KV cache') @($cText, $kv)
  $q.ub = Line $in @($cDim, 'Micro-batch') @($cText, $ub)
  if ($h -ge 8) {
    $order = @('name', 'load', 'cache', 'bw', 'ram', 'srvram', 'kv', 'ub'); if ($h -ge 9) { $order = @('name', 'load', 'cache', 'bw', 'ram', 'srvcpu', 'srvram', 'kv', 'ub') }
  } else {
    # few rows: L3 cache and RAM bandwidth together
    $b = 'n/a'; if ($c.Bw -gt 0) { $b = (Num $c.Bw 'F0') + ' GB/s' }
    $t = 'n/a'; if ($c.L3 -gt 0) { $t = Size-Text $c.L3 }
    $lab = 'RAM bandwidth '; if ($in -lt 32) { $lab = 'RAM ' }
    $q.both = Line $in @($cDim, 'L3 ', $cText, $t) @($cDim, $lab, $cText, $b)
    $order = @('name', 'load', 'both', 'ram', 'srvram', 'kv', 'ub')
  }
  $rows = @($order | Select-Object -First $h | ForEach-Object { $q[$_] })
  $nt = ''; if ($p.Id) { $nt = 'port ' + $p.Port; if (-not $p.Cmd) { $nt = 'run as admin for more' } }
  $ft = ''; if ($onWindows -and $c.Temp -lt 0 -and $c.Pow -lt 0 -and $script:cpuTick -gt 4) { $ft = 'no CPU sensors: see the README'; if ($ft.Length + 2 -gt $w - 4) { $ft = 'no sensor program open' } }
  return (Panel 'SYSTEM' $w (Fill $rows $h $in) $nt $ft)
}

function Bench-Panel([int]$w, [int]$h) {
  $b = $script:Bench; $in = $w - 4; $rows = @()
  if ($null -eq $b) {
    $rows += Line $in @($cDim, 'No benchmark running') $null
    $rows += Line $in @($cDim, 'It appears here when') $null
    $rows += Line $in @($cDim, 'a run starts') $null
    for ($i = 0; $i -lt 2; $i++) { $rows += Line $in @($cDim, ' ') $null }
    return (Panel 'BENCHMARK' $w (Fill $rows $h $in) '' '')
  }
  $f = $b.Done / [double]$b.Total
  $rows += Line $in @($cText, (Short $b.Name $in)) $null
  $rows += Line $in @($in, (Meter $f $in $script:G)) $null
  $rows += Line $in @($bold, '', $cText, (Num $b.Done 'F0'), $thin, '', $cDim, (' of ' + $b.Total)) @($cText, (Num ($f * 100) 'F0'), $cDim, '%')
  if ($b.Done -ge $b.Total) { $rows += Line $in @($cGreen, 'Completed', $cDim, (' in ' + (Clock $b.Sec))) $null }
  elseif ($script:P.Id -eq 0) { $rows += Line $in @($cAmber, 'Stopped', $cDim, ' - server is off') $null }
  elseif ($b.Eta -ge 0) {
    $left = [Math]::Max(0.0, $b.Eta - ($script:now - $b.At).TotalSeconds)
    $rows += Line $in @($cDim, 'Left  ', $cText, ('~' + (Clock $left))) @($cDim, 'ends ', $cText, ([datetime]::Now.AddSeconds($left).ToString('HH:mm', $inv)))
  } else { $rows += Line $in @($cDim, 'Left  estimating...') $null }
  $cutc = $cDim; if ($b.Cut -gt 0) { $cutc = $cRed }
  # narrow windows drop the word tok first, then the number of tokens
  $ct = 'cut ' + $b.Cut; $room = $in - 7 - $b.LastId.Length - $ct.Length; $x = ''
  foreach ($y in @(('  ' + (Num $b.LastTok 'N0') + ' tok  ' + $b.LastSec + 's'), ('  ' + (Num $b.LastTok 'N0') + '  ' + $b.LastSec + 's'), ('  ' + $b.LastSec + 's'))) { if ($y.Length -le $room) { $x = $y; break } }
  $rows += Line $in @($cDim, 'Last  ', $cText, $b.LastId, $cDim, $x) @($cutc, $ct)
  return (Panel 'BENCHMARK' $w (Fill $rows $h $in) '' '')
}

function Recent-Panel([int]$w, [int]$n) {
  $s = $script:S; $in = $w - 4; $rows = @()
  $mw = [Math]::Max(8, $in - 77); $max = [Math]::Max(1.0, $s.Peak)
  # the average of a short answer can exceed the peak, which is measured over 3 seconds
  for ($i = 0; $i -lt $n -and $i -lt $s.Recent.Count; $i++) { $c = $s.Recent[$i]; if ($c.OutMs -gt 0 -and $c.Out -ge 3) { $max = [Math]::Max($max, $c.Out / $c.OutMs * 1000) } }
  for ($i = 0; $i -lt $n; $i++) {
    if ($i -ge $s.Recent.Count) { $rows += Line $in @($cDim, ' ') $null; continue }
    $c = $s.Recent[$i]; $v = 0.0; $vt = '-'; if ($c.OutMs -gt 0 -and $c.Out -ge 3) { $v = $c.Out / $c.OutMs * 1000; $vt = Num $v 'F1' }
    $a = '     -'; if ($c.Acc -ge 0) { $a = (Num ($c.Acc * 100) 'F1').PadLeft(5) + '%' }
    $rows += Line $in @($cDim, ('#' + $c.Task).PadRight(9), $cDim, 'context ', $cText, (Num $c.Total 'N0').PadLeft(7), $cDim, '  out ', $cText, (Num $c.Out 'N0').PadLeft(6),
      $cDim, '  accept ', $cText, $a, $cDim, '  time ', $cText, (Clock $c.Sec).PadLeft(7), $cDim, '  ', $mw, (Slim ($v / $max) $mw $script:G), $cText, $vt.PadLeft(6), $cDim, ' t/s') $null
  }
  return (Panel 'RECENT ANSWERS' $w $rows '' '')
}

function Join-Panels([object[]]$ps) {
  $n = $ps[0].Count; $out = New-Object string[] $n
  for ($r = 0; $r -lt $n; $r++) { $t = $ps[0][$r]; for ($i = 1; $i -lt $ps.Count; $i++) { $t += ' ' + $ps[$i][$r] }; $out[$r] = $t }
  return , $out
}

# ---------------------------------------------------------------- frame
$script:cache = @{}; $script:gpuTick = 0
function Memo([string]$name, [string]$key, [scriptblock]$make) {
  $h = $script:cache[$name]
  if ($null -eq $h -or $h.Key -ne $key) { $h = @{ Key = $key; Val = [string[]](& $make) }; $script:cache[$name] = $h }
  return , $h.Val
}
$script:tick = 0; $script:frameMs = 0; $script:paused = $false; $script:now = [datetime]::UtcNow   # $now stands still while paused
function Build-Frame([int]$cols, [int]$H) {
  $s = $script:S; $p = $script:P
  $w = [Math]::Min($cols, 170); $pad = [int][Math]::Floor(($cols - $w) / 2)
  $L = New-Object System.Collections.Generic.List[string]
  $si = Status-Info
  $sym = $dot
  if ($si[0] -ne 'IDLE' -and $si[0] -ne 'OFFLINE' -and $p.Log) { $sym = $spin[$script:tick % $spin.Count] } elseif ($si[0] -eq 'OFFLINE') { $sym = $ring }
  $upt = ''; if ($p.Id -and $p.Start) { $upt = 'up ' + (Clock ($script:now - $p.Start).TotalSeconds) }
  $model = $s.Model -replace '\.gguf$', ''; if (-not $model) { $model = 'no model' }
  $draft = $s.Draft -replace '\.gguf$', ''
  $place = ($null -ne $script:Plan -and @($script:Gpu).Count -gt 0)
  # with the placement panel the big title waits for a taller window
  $logoAt = 38; if ($place) { $logoAt = 38 + (Place-Rows $true) + @($script:Gpu).Count }
  $logo = ($H -ge $logoAt -and $w -ge 110)
  if ($logo) {
    $t = 'LLAMA LIVE'; $bw = Big-Width $t; $big = Big-Text $t 'h'
    $side = @(@($si[1], ($sym + ' '), $bold, '', $si[1], $si[0], $thin, ''), @($cText, (Get-Date).ToString('HH:mm:ss', $inv), $cDim, ('   ' + $upt)), @($cDim, ''), @($cDim, 'Theme ', $cText, $script:themeName), @($cDim, ''))
    if ($script:paused) { $side[4] = @($cAmber, 'PAUSED') }
    $L.Add((' ' * $w))
    for ($i = 0; $i -lt 5; $i++) { $L.Add((Line $w @($cDim, ' ', $bw, $big[$i], $cDim, '   ') ($side[$i] + @($cDim, '  ')))) }
    $L.Add((' ' * $w))
  } else {
    $t = 'LLAMA LIVE'; $sb = New-Object System.Text.StringBuilder; [void]$sb.Append($bold)
    for ($i = 0; $i -lt $t.Length; $i++) { [void]$sb.Append($script:G[[int]($i * 100 / ($t.Length - 1))]).Append($t[$i]) }
    [void]$sb.Append($thin)
    $ps = ''; if ($script:paused) { $ps = '  PAUSED' }
    $L.Add((Line $w @($cDim, ' ', $t.Length, $sb.ToString(), $cDim, '   ', $si[1], ($sym + ' '), $bold, '', $si[1], $si[0], $thin, '', $cAmber, $ps) @($cDim, ($upt + '   '), $cText, (Get-Date).ToString('HH:mm:ss', $inv), $cDim, ' ')))
  }
  $mx = $w - 3; if ($draft) { $mx = $w - 3 - [Math]::Min(48, $draft.Length) - 12 }
  $seg = @($cDim, ' ', $cText, (Short $model $mx)); if ($draft) { $seg += @($cDim, '   drafter ', $cDim, (Short $draft 48)) }
  $L.Add((Line $w $seg $null))

  $used = $L.Count + 9 + 7 + 7 + 1
  $free = $H - $used
  # model placement: in full if there is room, otherwise one row per card
  $pr = 0; $pfull = $false
  if ($place) {
    if ($free - (Place-Rows $true) -ge 6) { $pfull = $true; $pr = Place-Rows $true } elseif ($free -ge (Place-Rows $false)) { $pr = Place-Rows $false }
    $free -= $pr
  }
  # the GPU panel grows (more cards, Memory bandwidth row) if there is room left for the recent answers
  $gh = 5; $gn = @($script:Gpu).Count; $steps = @([Math]::Max(9, (Gpu-Need))); if ($gn -ge 2) { $steps += ($gn * 3 + 1) } else { $steps += 6 }
  foreach ($x in $steps) { $more = $x - 5; if ($gh -eq 5 -and $more -gt 0 -and $free - $more -ge 4) { $gh = $x; $free -= $more } }
  $rec = 0
  if ($free -ge 3) { $rec = [Math]::Min(8, $free - 2); if ($free -gt 12) { $rec = [Math]::Min(12, 6 + [int][Math]::Floor(($free - 12) / 2)) }; $free -= ($rec + 2) }
  $ch = 7 + [Math]::Max(0, $free)
  $sw = 38
  # panels are redrawn only when their data change
  $base = $script:themeName + '|' + $cols + 'x' + $H + '|' + $si[0] + '|' + $script:logNo
  $a = [int][Math]::Floor(($w - 2) / 3); $c3 = $w - 2 - 2 * $a
  $avgKey = Num (Avg-Speed) 'F2'
  $p1 = Memo 'speed' "$base|$ch|$($s.Seen)|$($s.Now)|$($s.ReadTps)|$($s.Peak)|$($s.Low)|$avgKey" { Speed-Panel $sw ($ch - 7) }
  $p2 = Memo 'chart' "$base|$ch|$($s.Seen)|$($s.Peak)|$avgKey" { Chart-Panel ($w - $sw - 1) $ch }
  foreach ($x in (Join-Panels @($p1, $p2))) { $L.Add($x) }
  $p1 = Request-Panel $a
  $p2 = Memo 'draft' "$base|$($s.Accs.Count)|$($s.Draft)" { Draft-Panel $a }
  $p3 = Memo 'session' "$base|$($s.Reqs)|$($s.Gen)|$avgKey" { Session-Panel $c3 }
  foreach ($x in (Join-Panels @($p1, $p2, $p3))) { $L.Add($x) }
  $wide = -not $BenchDir; if ($wide) { $a = [int][Math]::Floor(($w - 1) / 2); $c3 = $w - 1 - $a }   # two panels instead of three
  $p1 = Memo 'gpu' "$base|$gh|$($script:gpuTick)" { Gpu-Panel $a $gh }
  $p2 = Memo 'system' "$base|$gh|$($p.Cpu)|$($p.Ram)|$($p.Id)|$($s.Ub)|$($script:cpuTick)" { $sysw = $a; if ($wide) { $sysw = $c3 }; System-Panel $sysw $gh }
  $row = @($p1, $p2); if (-not $wide) { $row += , (Bench-Panel $c3 $gh) }
  foreach ($x in (Join-Panels $row)) { $L.Add($x) }
  if ($pr -gt 0) { foreach ($x in (Memo 'place' "$base|$pfull|$($script:gpuTick)|$($script:planTick)|$($s.MoeCache)|$($s.Loaded)" { Place-Panel $w $pfull })) { $L.Add($x) } }
  if ($rec -gt 0) { foreach ($x in (Memo 'recent' "$base|$rec|$($s.Reqs)|$($s.Peak)" { Recent-Panel $w $rec })) { $L.Add($x) } }
  $err = ''
  if ($s.Err) { $err = 'last error: ' + $s.Err; if ($p.Id -and $null -ne $s.Offset) { $err = 'error ' + (Clock (($script:now - [datetime]'2020-01-01').TotalSeconds - $s.Offset - $s.ErrRel)) + ' ago: ' + $s.Err } }
  elseif ($p.Id -and -not $p.Log) { $err = 'no log: restart the server with --log-file'; if (-not $p.Cmd) { $err = 'no log found: run this dashboard as administrator' } }
  $keys = @($cDim, ' ', $cText, 'Q', $cDim, ' quit   ', $cText, 'T', $cDim, ' theme   ', $cText, 'C', $cDim, ' clear   ', $cText, 'P', $cDim, ' pause')
  if ($err) { $L.Add((Line $w ($keys + @($cRed, ('   ' + (Short $err ($w - 45))))) $null)) }
  else { $L.Add((Line $w $keys @($cDim, ((Short (Leaf $p.Log) 40) + '  ' + $script:frameMs + ' ms ')))) }

  $o = New-Object System.Text.StringBuilder
  [void]$o.Append($e + '[?2026h').Append($script:cBg)
  $left = ' ' * $pad
  for ($r = 0; $r -lt $H; $r++) {
    [void]$o.Append($e + '[' + ($r + 1) + ';1H')
    if ($r -lt $L.Count) { [void]$o.Append($left).Append($L[$r]) }
    if ($r -ge $L.Count -or $w -lt $cols) { [void]$o.Append($e + '[K') }
  }
  return $o.Append($e + '[?2026l').ToString()
}

# ---------------------------------------------------------------- startup and main loop
if ($onWindows) {
  try {
    $sig = '[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n); [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m); [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);'
    $k = Add-Type -MemberDefinition $sig -Name 'Vt' -Namespace 'LlamaLive' -PassThru
    $hOut = $k::GetStdHandle(-11); $mode = [uint32]0
    if ($k::GetConsoleMode($hOut, [ref]$mode)) { [void]$k::SetConsoleMode($hOut, ($mode -bor 4)) }
  } catch { }
}
$oldEnc = [Console]::OutputEncoding
$oldTitle = ''
try { $oldTitle = $Host.UI.RawUI.WindowTitle; $Host.UI.RawUI.WindowTitle = 'Llama Live' } catch { }
try { [Console]::OutputEncoding = $utf8 } catch { }
$stdout = [Console]::OpenStandardOutput()
function Emit([string]$t) { $b = $utf8.GetBytes($t); $stdout.Write($b, 0, $b.Length); $stdout.Flush() }
function Size {
  $W = 120; $H = 30
  try { $W = [Console]::WindowWidth; $H = [Console]::WindowHeight } catch { }
  return @($W, $H)
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$next = @{ Proc = 0; Gpu = 0; Cpu = 0; Ram = 0; Bench = 0 }
$prev = @(0, 0)
$run = $true
if (-not $Once) { Emit ($e + '[?1049h' + $e + '[?25l') }
try {
  while ($run) {
    $t0 = $sw.ElapsedMilliseconds
    if (-not $script:paused) {
      $script:now = [datetime]::UtcNow
      if ($t0 -ge $next.Proc) { Update-Process; $next.Proc = $t0 + 2000 }
      Update-Log
      if ($t0 -ge $next.Gpu) { Update-Gpu; $next.Gpu = $t0 + 2000 }
      if ($t0 -ge $next.Cpu) { Update-Cpu; $next.Cpu = $t0 + 2000 }
      Update-Plan
      Update-Theme
      if ($t0 -ge $next.Ram) { Update-Ram; $next.Ram = $t0 + 10000 }
      if ($t0 -ge $next.Bench) { Update-Bench; $next.Bench = $t0 + 3000 }
    }
    $z = Size
    if ($z[0] -ne $prev[0] -or $z[1] -ne $prev[1]) { Emit ($script:cBg + $e + '[2J'); $prev = $z }
    if ($z[0] -lt 100 -or $z[1] -lt 26) {
      Emit ($script:cBg + $e + '[2J' + $e + '[2;3H' + $cAmber + 'Please enlarge the window: at least 100 x 26' + $e + '[3;3H' + $cDim + ('now {0} x {1}  -  Q quits' -f $z[0], $z[1]))
    } else { Emit (Build-Frame $z[0] $z[1]) }
    $script:tick++
    $script:frameMs = $sw.ElapsedMilliseconds - $t0
    if ($Once) { break }
    $until = $t0 + [Math]::Max($RefreshMs, $script:frameMs * 3)
    do {
      try {
        while ([Console]::KeyAvailable) {
          $key = [Console]::ReadKey($true)
          switch ($key.Key) {
            'Q' { $run = $false }
            'Escape' { $run = $false }
            'T' { $names = @($themes.Keys); Set-Theme $names[([Array]::IndexOf($names, $script:themeName) + 1) % $names.Count]; if ($script:P.Id -eq 0 -or -not (Model-Theme)) { $script:homeTheme = $script:themeName }; $until = 0 }
            'C' { $script:S.Samples.Clear(); $script:S.Seen++; $script:S.Peak = 0.0; $script:S.Low = 0.0; $until = 0 }
            'P' { $script:paused = -not $script:paused; $until = 0 }
          }
        }
      } catch { }
      if ($run -and $sw.ElapsedMilliseconds -lt $until) { Start-Sleep -Milliseconds 40 }
    } while ($run -and $sw.ElapsedMilliseconds -lt $until)
  }
} finally {
  Emit ($e + '[0m')
  if (-not $Once) { Emit ($e + '[?25h' + $e + '[?1049l') } else { Emit "`r`n" }
  try { [Console]::OutputEncoding = $oldEnc } catch { }
  try { if ($oldTitle) { $Host.UI.RawUI.WindowTitle = $oldTitle } } catch { }
}
