# P0-1 Spike：X25519 可行性与 Noise_NK 夹具重放结论

> 状态：**已通过**。Paseo 协议层 relay E2EE（protected 模式）可在纯 Dart 内走通，不阻塞 P1。
> 参照物：`ref/paseo` 0.20.2 线（`packages/relay/src/noise/`、`docs/relay-endpoint-security.md`）。

## 1. 问题

Paseo relay 的 protected 模式使用 `Noise_NK_25519_ChaChaPoly_SHA256`（Noise rev 34），需要三件原语：X25519（DH）、ChaCha20-Poly1305（AEAD）、SHA-256/HMAC。Cuplivo 锁定依赖现状（spike 前）：

| 原语 | 锁定依赖中的可用性 |
| --- | --- |
| ChaCha20-Poly1305 | **有**：pointycastle 4.0.0 `stream/chacha20poly1305.dart`（`ChaCha20Poly1305(ChaCha7539Engine(), Poly1305())` + `AEADParameters`） |
| SHA-256 / HMAC | **有**：pointycastle `digests/sha256.dart`、`macs/hmac.dart`（注意其 `doFinal(out, off)` 两参签名；`HMac` 块长 64） |
| X25519 | **无**：pointycastle 4.0.0 的 ECC 曲线表（`lib/ecc/curves/`）只有 Weierstrass 曲线（secp/brainpool/prime 等），无 Curve25519 家族；注册表里也只有 OID 数据库提及 25519 字样 |

结论：选型顺序第 (1) 项（零新增依赖）不成立，按 plan §4.2 第 (2) 项回退到 `cryptography` 包。

## 2. 决议：新增 `cryptography ^2.9.0`，X25519 走纯 Dart 后端

- 新增依赖 `cryptography: ^2.9.0`（`pubspec.yaml` + 同提交 `pubspec.lock`，满足 `--enforce-lockfile`）。
- X25519 实现走 `package:cryptography/dart.dart` 的 `DartX25519`（纯 Dart 后端）：`sharedSecretSync(keyPairData:, remotePublicKey:)` 同步计算共享秘密，种子在内部经 `modifiedPrivateKeyBytes` 做 RFC 7748 clamping，公开密钥可由 `dh(secret, basepoint=9)` 派生。纯 Dart 后端无平台通道，五端（iOS/Android/macOS/Windows/Linux）一致可用，性能对单次握手与逐帧 DH（握手共 2 次 DH）绰绰有余。
- AEAD/SHA-256/HMAC 继续用既有 pointycastle，不重复引入。`cryptography` 仅用于 X25519 一处，封装在 `lib/core/services/paseo_client/crypto/x25519_dh.dart`（`CryptographyX25519`），Noise 状态机只依赖注入的 `NoiseDhFn` 签名——换后端不动协议层上层。
- spike 阶段曾用手写 RFC 7748 BigInt 阶梯在 `/tmp` 隔离工程重放夹具（已验证状态机语义正确，含密钥交换值与全部传输消息），该手写实现**不进仓库、不进生产代码**（plan §4.2 禁止手写曲线运算）。

## 3. 夹具重放证据

生产实现位于 `lib/core/services/paseo_client/crypto/`：

| 文件 | 内容 |
| --- | --- |
| `noise_nk.dart` | NK 握手状态机 + `CipherState`/`SymmetricState`/HKDF2（nonce = 4 字节 0 ‖ u64 LE 计数；认证失败不推进接收计数；split 后清临时密钥） |
| `protected_records.dart` | protected 记录分块（`kind‖flags‖totalLength(u32 BE)‖data`，块上限 65513，线上 `u16 BE 长度‖密文`；解码先验长度再分配，全部帧校验规则与 TS 版逐条对齐） |
| `x25519_dh.dart` | `CryptographyX25519`：同步 DH 回调（低阶点/全零结果拒绝）、密钥对派生与生成 |

测试：`test/core/services/paseo_client/crypto/noise_vectors_test.dart`

- 官方向量：`test/fixtures/paseo/nk-25519-chachapoly-sha256.json`（Paseo 自带夹具的 vendored 副本，源 `ref/paseo/packages/relay/src/noise/fixtures/nk-25519-chachapoly-sha256.json`，出处为 noise-c cacophony/basic 测试向量）——两组向量逐项核对：响应方公钥派生、msg1/msg2 密文与解密、`handshake_hash`（第二组）、split 后 4 条传输消息密文与解密。本地已用隔离工程（`/tmp/spike`，仅 pointycastle + 手写阶梯）先行重放全绿，实现语义与 TS 版一致；仓库内版本改用 `cryptography` 的 `DartX25519` 后端，由 CI 的 `flutter test` 复核同一批断言。
- 记录层：0 / 1 / 65513 / 65514 / 200000 字节往返、binary kind、篡改记录被拒且不消耗 nonce（正版记录随后仍可解）。
- 低阶点：全零对端公钥被拒（`NoiseProtocolError`）。

## 4. 与 TS 参考实现的对齐点（P1 实现 relay transport 时照此办）

依据 `ref/paseo/packages/relay/src/secure-channel.ts` 与 `docs/relay-endpoint-security.md`：

- prologue = ASCII `paseo-relay-e2ee/1`；envelope version 1。
- 客户端 hello：文本帧 JSON `{type:"e2ee_hello", key:<独立 legacy 临时公钥>, capabilities:{binaryCiphertext:true}, protected:{v:1, message:<b64 msg1>}}`，msg1 的 payload = 参数字节 `[0x01, 0x01]`（版本 1 + binaryCiphertext 标志），整帧 50 字节；**每 1000 ms 原样重发同一 hello 文本**直到收到 ready。
- ready：`{type:"e2ee_ready", protected:{v:1, message:<b64 msg2>}}`，msg2 payload = 选定参数；未知版本、保留标志位、或选了未曾提议的参数 → 握手失败关 4002。外层 `capabilities` 在 protected 模式下不被信任（不鉴权）。
- 只实现 protected：`minimumSecurityMode == protected`（或本地钉住）时遇到无 `protected` 字段的 legacy ready 立刻关 4002 且不发送任何 hello 凭据；`server_info.features.relayProtectedSecurity == true` 而当前是 legacy 同样关 4002。4002 不重连。记录失败关 4003。
- 协商出 binaryCiphertext 后文本/二进制应用帧都走 WS 二进制帧；接收侧同时接受 base64 文本记录（旧对端）。
- relay 客户端 URL：`wss://<endpoint>/ws?serverId=<id>&role=client&v=2`，不携带 `Authorization`。
- 帧上限：relay 32 MiB、直连 100 MiB（解压/分配守卫在 P1 frame 层落实）。

## 5. 许可与出处

夹具 JSON 与 protected-records 的结构移植自 Paseo（Apache-2.0），实现为按 Noise 规范（rev 34）与上列 TS 源码语义重写的 Dart 代码。P8 发版时在 `THIRD_PARTY_NOTICES.md` 登记 Paseo 的版权与 NOTICE，并保留夹具出处字符串（测试内已引用 `source` 字段）。
