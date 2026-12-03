"""生成 zfe 的应用图标 res/zfe.ico（16~256 多尺寸）和预览图。

原创设计（不是资源管理器的黄文件夹）：蓝紫渐变的文件夹，正面一道橙色的“之”字闪电——
Zig 的 Z 和“快”。Fluent 风格：圆角、柔和渐变、轻阴影。
16 / 20 / 24 px 用简化版（去掉纸张和阴影，闪电加粗），小尺寸也清楚。

用法：python3 tools/make_icon.py [预览图输出路径]
"""
import sys
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter

SS = 4  # 超采样倍数


def gradient(size, c0, c1, direction=(1, 1)):
    """线性渐变：沿 direction 从 c0 到 c1。"""
    w, h = size
    dx, dy = direction
    base = Image.new("RGBA", size)
    px = base.load()
    norm = (abs(dx) * (w - 1) + abs(dy) * (h - 1)) or 1
    for y in range(h):
        for x in range(w):
            t = (dx * x + dy * y) / norm
            t = min(1.0, max(0.0, t))
            px[x, y] = tuple(int(c0[i] + (c1[i] - c0[i]) * t) for i in range(4))
    return base


def hexc(s, a=255):
    s = s.lstrip("#")
    return (int(s[0:2], 16), int(s[2:4], 16), int(s[4:6], 16), a)


def fill_shape(canvas, draw_mask, fill):
    """draw_mask(ImageDraw) 画出形状的蒙版，再用 fill（颜色或图）填进 canvas。"""
    mask = Image.new("L", canvas.size, 0)
    draw_mask(ImageDraw.Draw(mask))
    if isinstance(fill, Image.Image):
        layer = fill
    else:
        layer = Image.new("RGBA", canvas.size, fill)
    canvas.alpha_composite(Image.composite(layer, Image.new("RGBA", canvas.size, (0, 0, 0, 0)), mask))
    return mask


def render(px, simple):
    """在 px×px 上画图标（内部按 256 设计网格、超采样）。"""
    n = px * SS
    k = n / 256.0

    def s(v):
        return v * k

    def box(x0, y0, x1, y1):
        return [s(x0), s(y0), s(x1), s(y1)]

    img = Image.new("RGBA", (n, n), (0, 0, 0, 0))

    # 文件夹背板（带标签）
    back = gradient((n, n), hexc("3A6FE8"), hexc("3324A8"))
    def back_mask(d):
        d.rounded_rectangle(box(22, 58, 234, 210), radius=s(18), fill=255)
        d.rounded_rectangle(box(22, 40, 112, 80), radius=s(16), fill=255)
        d.polygon([(s(92), s(40)), (s(112), s(40)), (s(134), s(62)), (s(134), s(80)), (s(92), s(80))], fill=255)
    fill_shape(img, back_mask, back)

    if not simple:
        # 夹在中间的纸
        fill_shape(img, lambda d: d.rounded_rectangle(box(40, 70, 216, 150), radius=s(10), fill=255), hexc("E9EEFB"))
        fill_shape(img, lambda d: d.rounded_rectangle(box(50, 62, 206, 140), radius=s(10), fill=255), hexc("FFFFFF"))
        # 正面板的阴影
        sh = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        ImageDraw.Draw(sh).rounded_rectangle(box(18, 104, 238, 228), radius=s(20), fill=(20, 10, 80, 110))
        sh = sh.filter(ImageFilter.GaussianBlur(s(7)))
        img.alpha_composite(sh)

    # 正面板
    front = gradient((n, n), hexc("5B9BFF"), hexc("6B3CF0"))
    top = 96 if not simple else 92
    fill_shape(img, lambda d: d.rounded_rectangle(box(16, top, 240, 222), radius=s(20), fill=255), front)
    if not simple:
        # 上沿一道高光
        hl = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        hd = ImageDraw.Draw(hl)
        hd.rounded_rectangle(box(16, top, 240, 222), radius=s(20), outline=(255, 255, 255, 90), width=max(1, int(s(3))))
        cut = Image.new("L", (n, n), 0)
        ImageDraw.Draw(cut).rectangle(box(0, 0, 256, top + 22), fill=255)
        img.alpha_composite(Image.composite(hl, Image.new("RGBA", (n, n), (0, 0, 0, 0)), cut))

    # 闪电（“之”字）
    if simple:
        bolt = [(158, 96), (82, 174), (124, 174), (102, 230), (182, 142), (142, 142), (170, 96)]
    else:
        bolt = [(150, 104), (96, 170), (128, 170), (110, 218), (168, 146), (136, 146), (160, 104)]
    pts = [(s(x), s(y)) for x, y in bolt]
    if not simple:
        bs = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        ImageDraw.Draw(bs).polygon([(x + s(3), y + s(4)) for x, y in pts], fill=(40, 10, 90, 120))
        bs = bs.filter(ImageFilter.GaussianBlur(s(4)))
        img.alpha_composite(bs)
    orange = gradient((n, n), hexc("FFD24A"), hexc("F7731D"), (0, 1))
    fill_shape(img, lambda d: d.polygon(pts, fill=255), orange)

    return img.resize((px, px), Image.LANCZOS)


def main():
    root = Path(__file__).resolve().parent.parent
    sizes = [16, 20, 24, 32, 40, 48, 64, 96, 128, 256]
    images = {sz: render(sz, simple=sz <= 24) for sz in sizes}
    out = root / "res" / "zfe.ico"
    big = images[256]
    big.save(out, format="ICO", sizes=[(s, s) for s in sizes], append_images=[images[s] for s in sizes if s != 256])
    print(f"写好 {out}（{out.stat().st_size} 字节）")
    if len(sys.argv) > 1:
        # 预览：浅色和深色底上各排一行
        pad = 24
        row_h = 256 + 2 * pad
        width = sum(sizes) + pad * (len(sizes) + 1)
        prev = Image.new("RGBA", (width, row_h * 2), (0, 0, 0, 0))
        d = ImageDraw.Draw(prev)
        d.rectangle([0, 0, width, row_h], fill=(243, 243, 243, 255))
        d.rectangle([0, row_h, width, row_h * 2], fill=(32, 32, 32, 255))
        for r in range(2):
            x = pad
            for sz in sizes:
                y = r * row_h + pad + (256 - sz)
                prev.alpha_composite(images[sz], (x, y))
                x += sz + pad
        prev.convert("RGB").save(sys.argv[1])
        print(f"预览 {sys.argv[1]}")


if __name__ == "__main__":
    main()
