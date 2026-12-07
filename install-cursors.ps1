<#
  奶蛙鼠标光标套装 · 安装脚本

  用法：
    双击 install.cmd              -> 交互式询问指针大小
    install.cmd 128               -> 直接按 128 像素安装
    powershell -File install-cursors.ps1 -CursorSize 96

  指针大小以像素为单位（16-256）。所有 .cur 都按目标尺寸从 1024x1024 母版
  等比重绘：画布正方形、等比缩放、内容不拉伸，热点按同一比例缩放。
#>
[CmdletBinding()]
param(
    [int]$CursorSize = 0
)

$ErrorActionPreference = "Stop"

$schemeName   = "NaiwaCursors"
$scriptRoot   = Split-Path -Parent $MyInvocation.MyCommand.Path
$installDir   = Join-Path $env:LOCALAPPDATA "Microsoft\Windows\Cursors\NaiwaCursors"
$cursorKey    = "HKCU:\Control Panel\Cursors"
$previousFile = Join-Path $installDir "previous-base-size.txt"
$minSize      = 16
$maxSize      = 256
$defaultSize  = 32

# ---------------------------------------------------------------------------
# .cur 生成器：在进程内编译，避免依赖任何外部工具或第三方库。
# ---------------------------------------------------------------------------
if (-not ('NaiwaCurBuilder' -as [type])) {
    Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;

public class NaiwaBuildResult
{
    public bool Ok;
    public int Frames;
    public int LargestSize;
    public string FrameList;
    public string HotspotList;
    public int MasterContentWidth;
    public int MasterContentHeight;
    public int ContentWidth;
    public int ContentHeight;
    public string Error;
}

public static class NaiwaCurBuilder
{
    // Windows 常用的光标档位；大于目标尺寸的档位不写入，避免把文件撑大。
    private static readonly int[] Standard = new int[] { 32, 48, 64, 128, 256 };

    public static int[] ResolveLadder(int target)
    {
        List<int> list = new List<int>();
        for (int i = 0; i < Standard.Length; i++)
        {
            if (Standard[i] <= target && !list.Contains(Standard[i])) list.Add(Standard[i]);
        }
        if (!list.Contains(target)) list.Add(target);
        list.Sort();
        return list.ToArray();
    }

    private static Bitmap LoadMaster(string path)
    {
        using (Bitmap raw = new Bitmap(path))
        {
            Bitmap copy = new Bitmap(raw.Width, raw.Height, PixelFormat.Format32bppArgb);
            using (Graphics g = Graphics.FromImage(copy))
            {
                g.CompositingMode = CompositingMode.SourceCopy;
                g.DrawImage(raw, new Rectangle(0, 0, raw.Width, raw.Height),
                    0, 0, raw.Width, raw.Height, GraphicsUnit.Pixel);
            }
            return copy;
        }
    }

    /// 量出不透明内容的像素边界；全透明时返回 -1。
    private static void GetContentRect(Bitmap bmp, out int minX, out int minY, out int maxX, out int maxY)
    {
        int w = bmp.Width;
        int h = bmp.Height;
        BitmapData bd = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        minX = w; minY = h; maxX = -1; maxY = -1;
        try
        {
            byte[] row = new byte[w * 4];
            for (int y = 0; y < h; y++)
            {
                Marshal.Copy(new IntPtr(bd.Scan0.ToInt64() + (long)y * bd.Stride), row, 0, row.Length);
                for (int x = 0; x < w; x++)
                {
                    if (row[x * 4 + 3] != 0)
                    {
                        if (x < minX) minX = x;
                        if (x > maxX) maxX = x;
                        if (y < minY) minY = y;
                        if (y > maxY) maxY = y;
                    }
                }
            }
        }
        finally { bmp.UnlockBits(bd); }
    }

    /// 等比缩放：整块画布按同一比例缩放并居中，宽高比恒定，绝不拉伸图形。
    private static Bitmap Resize(Bitmap src, int size)
    {
        Bitmap dst = new Bitmap(size, size, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(dst))
        {
            g.CompositingMode = CompositingMode.SourceCopy;
            g.CompositingQuality = CompositingQuality.HighQuality;
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.SmoothingMode = SmoothingMode.None;

            double scale = (double)size / (double)Math.Max(src.Width, src.Height);
            int w = (int)Math.Round(src.Width * scale);
            int h = (int)Math.Round(src.Height * scale);
            if (w < 1) w = 1;
            if (h < 1) h = 1;
            int ox = (size - w) / 2;
            int oy = (size - h) / 2;

            using (ImageAttributes ia = new ImageAttributes())
            {
                ia.SetWrapMode(WrapMode.TileFlipXY);
                g.DrawImage(src, new Rectangle(ox, oy, w, h),
                    0, 0, src.Width, src.Height, GraphicsUnit.Pixel, ia);
            }
        }
        return dst;
    }

    private static void WriteInt(byte[] buf, int offset, int value)
    {
        buf[offset] = (byte)(value & 0xFF);
        buf[offset + 1] = (byte)((value >> 8) & 0xFF);
        buf[offset + 2] = (byte)((value >> 16) & 0xFF);
        buf[offset + 3] = (byte)((value >> 24) & 0xFF);
    }

    private static void WriteShort(byte[] buf, int offset, int value)
    {
        buf[offset] = (byte)(value & 0xFF);
        buf[offset + 1] = (byte)((value >> 8) & 0xFF);
    }

    /// 生成一帧：BITMAPINFOHEADER + 自底向上 BGRA + 自底向上 1 位 AND 掩码。
    private static byte[] BuildPayload(Bitmap bmp, int size)
    {
        int xorLen = size * size * 4;
        int andRow = ((size + 31) / 32) * 4;
        int andLen = andRow * size;
        byte[] buf = new byte[40 + xorLen + andLen];

        WriteInt(buf, 0, 40);
        WriteInt(buf, 4, size);
        WriteInt(buf, 8, size * 2);   // XOR 与 AND 两段合计高度
        WriteShort(buf, 12, 1);
        WriteShort(buf, 14, 32);
        WriteInt(buf, 16, 0);
        WriteInt(buf, 20, xorLen);

        BitmapData bd = bmp.LockBits(new Rectangle(0, 0, size, size), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            byte[] row = new byte[size * 4];
            for (int y = 0; y < size; y++)
            {
                Marshal.Copy(new IntPtr(bd.Scan0.ToInt64() + (long)y * bd.Stride), row, 0, row.Length);
                int dstRow = 40 + (size - 1 - y) * size * 4;
                int andRowBase = 40 + xorLen + (size - 1 - y) * andRow;
                for (int x = 0; x < size; x++)
                {
                    int src = x * 4;
                    int dst = dstRow + src;
                    byte alpha = row[src + 3];
                    // LockBits(Format32bppArgb) 在内存里是 B,G,R,A 顺序
                    buf[dst] = row[src];           // B
                    buf[dst + 1] = row[src + 1];   // G
                    buf[dst + 2] = row[src + 2];   // R
                    buf[dst + 3] = alpha;          // A
                    if (alpha == 0)
                    {
                        buf[andRowBase + (x >> 3)] |= (byte)(0x80 >> (x & 7));
                    }
                }
            }
        }
        finally { bmp.UnlockBits(bd); }

        return buf;
    }

    private static int ClampHot(double value, int limit)
    {
        // 与母版制作时一致的取整方式：.5 取偶数（4.5 -> 4，62.5 -> 62），
        // 这样同一素材在不同档位之间的热点位置不会差一像素。
        int v = (int)Math.Round(value, MidpointRounding.ToEven);
        if (v < 0) v = 0;
        if (v > limit) v = limit;
        return v;
    }

    /// 自检：用已知长宽比（2:1）的合成图形走一遍完整流程，量各档输出的实际长宽比。
    /// 这条断言直接证明"等比缩放、不拉伸"，不依赖任何外部素材。
    public static string SelfTest()
    {
        List<string> issues = new List<string>();
        string dir = Path.Combine(Path.GetTempPath(), "naiwa-selftest-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir);
        try
        {
            int[] sizes = new int[] { 64, 128, 256 };
            foreach (int size in sizes)
            {
                string path = Path.Combine(dir, "aspect_" + size + ".cur");
                using (Bitmap probe = new Bitmap(1024, 1024, PixelFormat.Format32bppArgb))
                {
                    using (Graphics g = Graphics.FromImage(probe))
                    {
                        g.Clear(Color.Transparent);
                        using (SolidBrush b = new SolidBrush(Color.FromArgb(255, 200, 60, 60)))
                        {
                            // 400 x 200 的椭圆，长宽比 2.0
                            g.FillEllipse(b, 312, 412, 400, 200);
                        }
                    }
                    string tmpMaster = Path.Combine(dir, "probe_" + size + ".png");
                    probe.Save(tmpMaster, ImageFormat.Png);

                    NaiwaBuildResult built = Build(tmpMaster, size, 512, 512, path);
                    if (!built.Ok) { issues.Add("自检无法生成 " + size + "px: " + built.Error); continue; }

                    NaiwaBuildResult check = Verify(path);
                    if (!check.Ok) { issues.Add("自检无法读回 " + size + "px: " + check.Error); continue; }

                    double aspect = check.ContentHeight > 0
                        ? (double)check.ContentWidth / (double)check.ContentHeight : 0.0;
                    // 允许 2 像素的边界量化误差
                    double tolerance = 2.0 / Math.Max(1.0, check.ContentHeight) * 2.0;
                    if (Math.Abs(aspect - 2.0) > Math.Max(tolerance, 0.06))
                    {
                        issues.Add(string.Format("自检 {0}px 长宽比 {1:F3}，期望 2.0", size, aspect));
                    }
                }
            }
        }
        finally
        {
            try { Directory.Delete(dir, true); } catch { }
        }
        return issues.Count == 0 ? "" : string.Join("; ", issues.ToArray());
    }

    public static NaiwaBuildResult Build(string masterPath, int target, int hotX256, int hotY256, string outPath)
    {
        NaiwaBuildResult result = new NaiwaBuildResult();
        result.Ok = false;
        try
        {
            int[] ladder = ResolveLadder(target);
            List<byte[]> payloads = new List<byte[]>();
            List<int[]> hotspots = new List<int[]>();

            using (Bitmap master = LoadMaster(masterPath))
            {
                int mx0, my0, mx1, my1;
                GetContentRect(master, out mx0, out my0, out mx1, out my1);
                result.MasterContentWidth = mx1 < 0 ? 0 : mx1 - mx0 + 1;
                result.MasterContentHeight = my1 < 0 ? 0 : my1 - my0 + 1;

                foreach (int s in ladder)
                {
                    using (Bitmap frame = Resize(master, s))
                    {
                        payloads.Add(BuildPayload(frame, s));
                        int hx = ClampHot(hotX256 * (double)s / 256.0, s - 1);
                        int hy = ClampHot(hotY256 * (double)s / 256.0, s - 1);
                        hotspots.Add(new int[] { hx, hy });
                    }
                }
            }

            using (FileStream fs = new FileStream(outPath, FileMode.Create, FileAccess.Write))
            using (BinaryWriter bw = new BinaryWriter(fs))
            {
                bw.Write((short)0);
                bw.Write((short)2);
                bw.Write((short)ladder.Length);
                int offset = 6 + 16 * ladder.Length;
                for (int i = 0; i < ladder.Length; i++)
                {
                    int s = ladder[i];
                    bw.Write((byte)(s >= 256 ? 0 : s));
                    bw.Write((byte)(s >= 256 ? 0 : s));
                    bw.Write((byte)0);
                    bw.Write((byte)0);
                    bw.Write((short)hotspots[i][0]);
                    bw.Write((short)hotspots[i][1]);
                    bw.Write(payloads[i].Length);
                    bw.Write(offset);
                    offset += payloads[i].Length;
                }
                for (int i = 0; i < payloads.Count; i++) bw.Write(payloads[i]);
                bw.Flush();
            }

            result.Frames = ladder.Length;
            result.LargestSize = ladder[ladder.Length - 1];
            List<string> names = new List<string>();
            for (int i = 0; i < ladder.Length; i++) names.Add(ladder[i].ToString());
            result.FrameList = string.Join(";", names.ToArray());
            List<string> hotNames = new List<string>();
            for (int i = 0; i < hotspots.Count; i++) hotNames.Add(hotspots[i][0] + "," + hotspots[i][1]);
            result.HotspotList = string.Join(";", hotNames.ToArray());
            result.Ok = true;
        }
        catch (Exception ex)
        {
            result.Error = ex.Message;
        }
        return result;
    }

    /// 重新读取刚写出的文件：逐帧校验目录与 BMP 头，并量出最大帧的实际内容尺寸。
    public static NaiwaBuildResult Verify(string path)
    {
        NaiwaBuildResult result = new NaiwaBuildResult();
        result.Ok = false;
        try
        {
            byte[] data = File.ReadAllBytes(path);
            if (data.Length < 6) { result.Error = "文件过短"; return result; }
            if ((data[2] | (data[3] << 8)) != 2) { result.Error = "类型不是 CUR"; return result; }
            int count = data[4] | (data[5] << 8);
            if (count < 1) { result.Error = "没有帧"; return result; }

            List<string> names = new List<string>();
            List<string> hotspots = new List<string>();
            int largestSize = 0;
            int largestOffset = 0;

            for (int i = 0; i < count; i++)
            {
                int e = 6 + 16 * i;
                if (e + 16 > data.Length) { result.Error = "目录越界"; return result; }
                int w = data[e];
                int size = (w == 0) ? 256 : w;
                int hx = data[e + 4] | (data[e + 5] << 8);
                int hy = data[e + 6] | (data[e + 7] << 8);
                int len = data[e + 8] | (data[e + 9] << 8) | (data[e + 10] << 16) | (data[e + 11] << 24);
                int off = data[e + 12] | (data[e + 13] << 8) | (data[e + 14] << 16) | (data[e + 15] << 24);

                if (off < 0 || len < 0 || (long)off + len > data.Length) { result.Error = "负载越界"; return result; }
                if (hx >= size || hy >= size) { result.Error = "热点越界"; return result; }

                if (BitConverter.ToInt32(data, off) != 40) { result.Error = "BMP 头长度异常"; return result; }
                if (BitConverter.ToInt32(data, off + 4) != size) { result.Error = "帧宽与目录不符"; return result; }
                if (BitConverter.ToInt32(data, off + 8) != size * 2) { result.Error = "帧高与目录不符"; return result; }
                int expectLen = 40 + size * size * 4 + (((size + 31) / 32) * 4) * size;
                if (len != expectLen) { result.Error = "负载长度不符"; return result; }

                names.Add(size.ToString());
                hotspots.Add(hx + "," + hy);
                if (size > largestSize) { largestSize = size; largestOffset = off; }
            }

            // 按 alpha 量出最大帧的实际内容尺寸
            int px = largestOffset + 40;
            int minX = largestSize, minY = largestSize, maxX = -1, maxY = -1;
            for (int y = 0; y < largestSize; y++)
            {
                int rowBase = px + (largestSize - 1 - y) * largestSize * 4;
                for (int x = 0; x < largestSize; x++)
                {
                    if (data[rowBase + x * 4 + 3] != 0)
                    {
                        if (x < minX) minX = x;
                        if (x > maxX) maxX = x;
                        if (y < minY) minY = y;
                        if (y > maxY) maxY = y;
                    }
                }
            }

            result.ContentWidth = maxX < 0 ? 0 : maxX - minX + 1;
            result.ContentHeight = maxY < 0 ? 0 : maxY - minY + 1;
            result.LargestSize = largestSize;
            result.Frames = count;
            result.FrameList = string.Join(";", names.ToArray());
            result.HotspotList = string.Join(";", hotspots.ToArray());
            result.Ok = true;
        }
        catch (Exception ex)
        {
            result.Error = ex.Message;
        }
        return result;
    }
}
'@
}

# ---------------------------------------------------------------------------
# 交互
# ---------------------------------------------------------------------------
function Get-CurrentBaseSize {
    try {
        $value = (Get-ItemProperty -Path $cursorKey -Name CursorBaseSize -ErrorAction Stop).CursorBaseSize
        if ($null -ne $value -and $value -ge $minSize -and $value -le $maxSize) { return [int]$value }
    } catch { }
    return $defaultSize
}

function Ask-CursorSize {
    param([int]$Current)

    $presets = @(32, 48, 64, 96, 128, 160, 192, 256)
    Write-Host ""
    Write-Host "  奶蛙指针 · 安装" -ForegroundColor Cyan
    Write-Host "  ------------------------------"
    Write-Host ("  当前系统指针大小: {0} 像素" -f $Current)
    Write-Host ("  可输入范围: {0} - {1} 像素" -f $minSize, $maxSize)
    Write-Host ("  常用档位: {0}" -f ($presets -join "  "))
    Write-Host "  所有图形按同一比例缩放，不会拉伸变形。"
    Write-Host ""

    while ($true) {
        $raw = Read-Host ("请输入指针大小，直接回车 = {0}" -f $Current)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $Current }

        $parsed = 0
        if (-not [int]::TryParse($raw.Trim(), [ref]$parsed)) {
            Write-Host "  只能输入整数像素值，请重新输入。" -ForegroundColor Yellow
            continue
        }
        if ($parsed -lt $minSize -or $parsed -gt $maxSize) {
            Write-Host ("  超出范围，请输入 {0} - {1} 之间的数值。" -f $minSize, $maxSize) -ForegroundColor Yellow
            continue
        }
        if ($parsed -lt 32) {
            Write-Host "  提示: 小于 32 像素会比系统默认还小，部分程序会自动放大显示。" -ForegroundColor Yellow
        }
        return $parsed
    }
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
$manifestPath = Join-Path $scriptRoot "manifest.json"
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "缺少 manifest.json，请保留完整目录结构后重试。"
}

$manifest  = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
$masterDir = Join-Path $scriptRoot "cursor_assets\masters"

# 0 是"没指定"的哨兵；其余任何越界值（包括负数）都直接报错，不再静默转成询问。
if ($CursorSize -eq 0) {
    $CursorSize = Ask-CursorSize -Current (Get-CurrentBaseSize)
}
elseif ($CursorSize -lt $minSize -or $CursorSize -gt $maxSize) {
    throw ("指针大小必须在 {0} - {1} 像素之间，收到 {2}。" -f $minSize, $maxSize, $CursorSize)
}

$selfTest = [NaiwaCurBuilder]::SelfTest()
if (-not [string]::IsNullOrEmpty($selfTest)) {
    throw ("等比缩放自检未通过，已停止安装: " + $selfTest)
}

$ladder = [NaiwaCurBuilder]::ResolveLadder($CursorSize) -join " / "
Write-Host ""
Write-Host ("正在按 {0} 像素重绘 {1} 个状态（档位: {2}）..." -f $CursorSize, $manifest.states.Count, $ladder)

New-Item -ItemType Directory -Force -Path $installDir | Out-Null

# 记录安装前的基准大小，供 restore 还原。
if (-not (Test-Path -LiteralPath $previousFile)) {
    Set-Content -LiteralPath $previousFile -Value (Get-CurrentBaseSize) -Encoding ASCII
}

# 不直接依赖 $env:TEMP：某些环境（服务账户、精简系统）里它可能为空。
$tempRoot = [System.IO.Path]::GetTempPath()
$staging  = Join-Path $tempRoot ("naiwa-cursors-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $staging -Force | Out-Null

try {
    foreach ($state in $manifest.states) {
        $master = Join-Path $masterDir $state.master
        if (-not (Test-Path -LiteralPath $master)) {
            throw ("缺少母版图: {0}" -f $state.master)
        }

        $out = Join-Path $staging $state.file
        $built = [NaiwaCurBuilder]::Build(
            $master,
            $CursorSize,
            [int]$state.hotspot_256[0],
            [int]$state.hotspot_256[1],
            $out)

        if (-not $built.Ok) {
            throw ("生成 {0} 失败: {1}" -f $state.file, $built.Error)
        }

        $checked = [NaiwaCurBuilder]::Verify($out)
        if (-not $checked.Ok) {
            throw ("校验 {0} 失败: {1}" -f $state.file, $checked.Error)
        }
        if ($checked.Frames -ne $built.Frames) {
            throw ("{0} 帧数不一致: 写入 {1}, 读回 {2}" -f $state.file, $built.Frames, $checked.Frames)
        }
        if ($checked.FrameList -ne $built.FrameList) {
            throw ("{0} 档位不一致: 写入 {1}, 读回 {2}" -f $state.file, $built.FrameList, $checked.FrameList)
        }
        # 等比性由几何构造保证：两轴共用同一个缩放系数。这里只做结构与非空校验，
        # 等比本身由启动时的 SelfTest 用已知 2:1 图形实测证明。
        if ($checked.ContentWidth -lt 1 -or $checked.ContentHeight -lt 1) {
            throw ("{0} 输出内容为空" -f $state.file)
        }
    }

    # 全部生成并校验通过后才落到安装目录，避免半套文件。
    Get-ChildItem -LiteralPath $staging -Filter *.cur | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $installDir $_.Name) -Force
    }

    # 注册表：角色 -> 新光标
    $schemeValues = @()
    Set-ItemProperty -Path $cursorKey -Name "(default)" -Value $schemeName
    foreach ($state in $manifest.states) {
        $target = Join-Path $installDir $state.file
        Set-ItemProperty -Path $cursorKey -Name $state.registry_key -Value $target
        $schemeValues += $target
    }

    $schemeKey = Join-Path $cursorKey "Schemes"
    New-Item -Path $schemeKey -Force | Out-Null
    Set-ItemProperty -Path $schemeKey -Name $schemeName -Value ($schemeValues -join ",")

    # 三处状态必须一起改，光标大小才会真正生效：
    #   CursorBaseSize —— 按多少像素渲染
    #   Scheme Source  —— 1 表示使用自定义方案（不改它，系统可能回落到内置档位）
    #   Accessibility\CursorSize —— 设置界面的 1-15 档，会覆盖 CursorBaseSize，必须同步
    New-ItemProperty -Path $cursorKey -Name "CursorBaseSize" -Value $CursorSize -PropertyType DWord -Force | Out-Null
    New-ItemProperty -Path $cursorKey -Name "Scheme Source" -Value 1 -PropertyType DWord -Force | Out-Null

    # 1-15 档位：1 对应 32 像素，每档 16 像素。
    if ($CursorSize -ge 32) {
        $accessStep = [int][math]::Round(($CursorSize - 32) / 16.0) + 1
    }
    else {
        $accessStep = 1
    }
    if ($accessStep -lt 1) { $accessStep = 1 }
    if ($accessStep -gt 15) { $accessStep = 15 }

    $accessKey = "HKCU:\Software\Microsoft\Accessibility"
    New-Item -Path $accessKey -Force | Out-Null
    New-ItemProperty -Path $accessKey -Name "CursorSize" -Value $accessStep -PropertyType DWord -Force | Out-Null

    Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class NaiwaCursorRefresh {
    [DllImport("user32.dll", EntryPoint="SystemParametersInfoW", SetLastError=true)]
    public static extern bool Apply(uint action, uint parameter, IntPtr data, uint flags);
    [DllImport("user32.dll", EntryPoint="SystemParametersInfoW", SetLastError=true)]
    public static extern bool ApplySize(uint action, uint parameter, IntPtr data, uint flags);
}
"@
    # 关键：SPI_SETCURSORS(0x0057) 只重载光标文件，不会重新读取 CursorBaseSize。
    # 未公开的 0x2029 带非零 pvParam 才会按像素值重建光标缓存，这是"不用注销就生效"的那一步。
    $applied = $false
    try {
        [NaiwaCursorRefresh]::ApplySize(0x2029, 0, [IntPtr]$CursorSize, 0x0001) | Out-Null
        $applied = $true
    }
    catch { }

    try {
        [NaiwaCursorRefresh]::Apply(0x0057, 0, [IntPtr]::Zero, 0x0002) | Out-Null
        $applied = $true
    }
    catch { }

    if (-not $applied) {
        Write-Host "提示: 即时刷新指针失败，注销并重新登录后生效。" -ForegroundColor Yellow
    }

    Write-Host ""
    Write-Host ("已安装: {0}" -f $schemeName) -ForegroundColor Green
    Write-Host ("指针大小: {0} 像素（可访问性档位 {1}/15）" -f $CursorSize, $accessStep)
    Write-Host ("文件位置: {0}" -f $installDir)
    Write-Host ""
    Write-Host "指针应当已经立即改变，不需要注销。"
    Write-Host "若仍是旧大小，把鼠标移到桌面上晃动一下；仍不生效再运行一次本脚本。"
    Write-Host "恢复系统默认指针: 运行 restore.cmd"
}
finally {
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
}
