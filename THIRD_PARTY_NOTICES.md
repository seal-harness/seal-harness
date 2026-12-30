# Third-party notices

## pi-vcc

The optional VCC conversation compaction
(`src/Seal/Agent/VccCompaction.hs`) and session recall
(`src/Seal/Agent/VccRecall.hs`, `src/Seal/ISA/Ops/Vcc.hs`) are a Haskell port
of **pi-vcc**, the algorithmic conversation compactor for Pi, by **sting8k**:

<https://github.com/sting8k/pi-vcc>

The original work is licensed under the MIT License, reproduced below:

```
MIT License

Copyright (c) 2026 sting8k

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

pi-vcc in turn credits VCC (<https://github.com/lllyasviel/VCC>), pi-blackhole
(<https://github.com/k0valik/pi-blackhole>) for recall `mode:"touched"` and
`#N:path` drill-down, and monotykamary/pi-vcc for the invisible auto-continue
pattern.
