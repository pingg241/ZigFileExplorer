# 测试数据

- `sample.zip`：zip 解析测试用。
- `lzma_plain.bin`：LZMA 测试的原文（随机拼的单词 + 随机字节）。
- `lzma2.bin`、`lzma2_prop.bin`：Python `lzma.compress(..., format=FORMAT_RAW, filters=[LZMA2, dict_size=1 MiB])`
  压的原始 LZMA2 流和对应的字典大小属性字节。
- `lzma1.lzma`：Python `lzma.compress(..., format=FORMAT_ALONE)`（.lzma 文件：5 字节属性 + 8 字节大小 + 数据）。
- `bcj_plain.bin` / `bcj_lzma2.bin`：x86 过滤器 + LZMA2（`filters=[FILTER_X86, FILTER_LZMA2]`）。
- `delta_lzma2.bin`：Delta（距离 4）+ LZMA2，原文是 `lzma_plain.bin`。
- `sample.7z`：照 7-Zip 的 DOC/7zFormat.txt 拼的 7z：一个 LZMA2 固实文件夹（3 个文件）、空文件夹、空文件、
  中文名，头用 LZMA 压缩（kEncodedHeader）。真正 7-Zip 压的包在 CI 里测（.github/workflows/windows.yml）。

压缩都用 Python 自带的 `lzma` 模块（liblzma），所以解出来和原文一致就说明解码器和 liblzma 的编码器对得上。
- arm64_plain.bin / arm64.xz：随机拼的 ARM64 指令（BL、ADRP 等），`xz --arm64 --lzma2`（XZ Utils 5.4.5）压的，测 ARM64 过滤器。
- bcj2.7z / bcj2_plain.bin：随机拼的 x86 字节（含 E8 / E9 / 0F 8x 跳转），用自写的 BCJ2 编码器（照 LZMA SDK Bcj2.c 解码器反推）拆成 4 个流，主流、CALL、JMP 各用 LZMA 压，拼成一个 BCJ2 + 3×LZMA 的 7z。真 7-Zip 压的 BCJ2 由 Windows CI 端到端（-mx9）验证。
