# HotspotCC（控制中心独立个人热点开关 · Roothide）

适配 **iPhone 14 Pro Max（A16 `arm64e`）/ iOS 16.2 / Roothide 越狱**（需在 Sileo 中已安装 `CCSupport`）。

## 功能特点
- **独立磁贴**：直接出现在控制中心主界面，无需再长按展开通讯模块。
- **单击开关**：直接开启/关闭个人热点，与系统原生个人热点状态实时双向同步，开启高亮采用原生绿色。
- **长按进设置**：长按磁贴触发轻微震动反馈并直接跳转「设置 → 个人热点」页面，同时自动收起控制中心且防止松手误开关。

## GitHub Actions 免费云编译步骤
1. 在 GitHub 新建一个仓库（公开/私有均可），把本文件夹里的全部文件（**注意包含隐藏目录 `.github/workflows/build.yml`**）上传推送到 `main` 分支。
2. 打开仓库顶部的 **Actions** 标签页，等待约 30 秒自动编译完成（若未自动触发，可点左侧 `Build HotspotCC (Roothide DEB)` → 右侧 **Run workflow**）。
3. 进入最新一次成功构建记录，在底部的 **Artifacts** 处下载 `HotspotCC-roothide-deb`，解压得到 `HotspotCC_v1.0.0_roothide.deb`。

## 手机安装与启用步骤
1. 将 `HotspotCC_v1.0.0_roothide.deb` 传到手机，使用 **Sileo** 或 **Filza** 安装（确保已安装 `CCSupport`）。
2. 安装完成后点 **重启主屏幕（Respring）**。
3. 打开 **系统设置 → 控制中心**，在「更多控制」中找到绿底双环图标的 **「个人热点」**，点左侧绿色 `+` 添加即可任意拖动排序。
