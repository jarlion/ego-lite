---
AIGC:
    Label: "1"
    ContentProducer: 001191440300708461136T1XGW3
    ProduceID: 76fcb247f730673e43b0cc25be4ed703_691471e9fa9f11f1b4df52540072b1e8
    ReservedCode1: d/TMkE/ll9u0NKQCSxS2lolZKYGznqNxZjYC2OOgvj6IvkJTW8ymywg4hIM6C0oMNzjfg9/B7drVWSiiXoYUGO8orKJHwluI1D+57rxCYqIi3edljPsVuhDJnFl3MN2idWxo6d/NmWWsfvCPKvhelpVJD+JHS2ZvFfGGMOWMx4o2mH+wiygomedOssA=
    ContentPropagator: 001191440300708461136T1XGW3
    PropagateID: 76fcb247f730673e43b0cc25be4ed703_691471e9fa9f11f1b4df52540072b1e8
    ReservedCode2: d/TMkE/ll9u0NKQCSxS2lolZKYGznqNxZjYC2OOgvj6IvkJTW8ymywg4hIM6C0oMNzjfg9/B7drVWSiiXoYUGO8orKJHwluI1D+57rxCYqIi3edljPsVuhDJnFl3MN2idWxo6d/NmWWsfvCPKvhelpVJD+JHS2ZvFfGGMOWMx4o2mH+wiygomedOssA=
---

# ego (lite) 便携版 → GitHub 发布 / CI 构建

本目录是给「把 ego lite 口袋版发布到 GitHub Releases」准备的两条路径之一所需的全部文件。

## 现状（2026-12-18 核查）

| 项目 | 结果 |
|---|---|
| Edge 浏览器 GitHub 登录态 | **未登录**（首页右上角为 Sign in / Sign up，仓库页同样为匿名态） |
| 本机 git | 已安装 `d:\Program Files\Git\cmd\git.exe` |
| GitHub CLI (gh) | 未安装 |
| 待发布产物 | `ego-lite-portable-0.6.5.32.zip`（284.7 MB，1089 条目） |
| 便携目录 | `D:\app\ego-lite-portable`（606 MB，含 Application / User Data / 启动器 / 说明） |
| 官方更新通道 | `https://update.citrolabs.ai/service/update2`（Omaha protocol 4.0，实测可用） |

因为浏览器没有登录会话，**创建仓库、发布 Release、推送 CI 工作流这三件事都需要 GitHub 认证**，当前无法直接完成，必须先登录（或提供 PAT）。

## 路径 A：直接上传现成的 zip 到 Release

前提：Edge 已登录 GitHub（或提供有 `repo` 权限的 PAT）。

1. 在 Edge 登录 GitHub；
2. 告诉我，我会用浏览器操作：新建仓库（如 `ego-lite-portable`）→ 创建 tag/Release（如 `v0.6.5.32`）→ 上传 284.7 MB 的 zip 作为 Release 资产；
3. 若网页上传大文件超时，改用 API 分块或 `gh release upload`（需先装 gh 或给 PAT）。

## 路径 B：用 GitHub Actions 在线重建（本目录已备好）

把本目录内容推到任意一个你有写权限的仓库（public/private 均可）：

```
ego-lite-portable/
├─ .github/workflows/build-ego-lite-portable.yml
└─ scripts/build-ego-lite-portable.ps1
```

推上后：

- 仓库 Actions 页 → `build-ego-lite-portable` → Run workflow（`version` 留空或填 `0.0.0.0` 取最新）；
- 也支持每周一 03:00 UTC 定时构建；
- 打 tag（如 `git tag v0.6.5.32 && git push origin v0.6.5.32`）会自动创建 Release 并上传 zip。

工作流做的事（全部在 `windows-latest` 上，约 15-30 分钟）：

1. POST Omaha `update2` 接口，取最新版本号 / 下载 URL / SHA256；
2. `curl.exe` 下载 `ego-<ver>-x64.crx3`（约 259 MB），校验 SHA256；
3. 按 CRX3 结构（`Cr24` + version 3 + header_len + zip）剥离 12+header_len 字节，从内层 zip 提取 `mini_installer_uncompressed.exe`（约 582 MB）；
4. 以 `--do-not-launch-chrome --ego-lite` 用户级安装到 `%LOCALAPPDATA%\Citro Labs\ego lite`；
5. `robocopy` 复制为便携目录，写入 `Start-ego-lite.bat`（带 `--user-data-dir` 指向包内 `User Data`）与 `README.txt`；
6. `ZipFile::CreateFromDirectory` 打包成 `ego-lite-portable-<ver>.zip`，输出并回写 SHA256 到 Job Summary；
7. 上传 artifact（保留 14 天）；tag 触发时额外 `gh release create/upload`。

脚本也可在本机直接跑（需 PowerShell 7）：

```powershell
pwsh ./scripts/build-ego-lite-portable.ps1 -OutDir artifacts -WorkDir work
```

## 已验证 / 未验证

已验证（本机实测）：

- Omaha 查询返回 `0.6.5.32`、271,549,739 字节、SHA256 `f64c1b29...c1ad6`、目标条目 `mini_installer_uncompressed.exe`；
- CRX3 解析逻辑（用构造的 `Cr24`+1093 字节 header+zip 样本跑通，偏移与提取结果正确）；
- 安装器 `mini_installer_uncompressed.exe --do-not-launch-chrome --ego-lite` 在本机曾成功装出 `%LOCALAPPDATA%\Citro Labs\ego lite`（721 文件 / 582 MB）；
- PowerShell 脚本语法检查 0 错误。

未验证（只能在 runner 上才能确认）：

- GitHub 托管 runner 上 Chromium 系安装器能否在无交互会话下完成安装（若失败，脚本会打印 `%TEMP%\*installer*.log` 尾部并退出，便于二次调整）；
- 285 MB 资产经网页上传是否稳定（超时则走 gh/API）。

## 说明

- 便携版来源是 Citro Labs 官方更新通道的应用包，非重打包修改；请自行确认再分发是否符合其许可条款。
- 便携版已不包含 EgoUpdater，不会自动升级；需要新版本就重跑脚本。
*（内容由AI生成，仅供参考）*
