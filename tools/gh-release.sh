#!/bin/bash
# 把当前 dist/NewWin-<版本>.dmg 发到 GitHub Releases。
#
# 用法：
#   GH_TOKEN=ghp_xxx bash tools/gh-release.sh          # 版本号取自 Info.plist
#   GH_TOKEN=ghp_xxx bash tools/gh-release.sh 1.5      # 或显式指定
#
# 前提：已经跑过 build.sh，dist/ 里有对应 DMG。
# 令牌只从环境变量读，不落盘、不进 git。
set -euo pipefail
cd "$(dirname "$0")/.."

OWNER="FANCGG"
REPO="NewWin"
VER="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)}"
DMG="dist/NewWin-${VER}.dmg"
TAG="v${VER}"

[ -n "${GH_TOKEN:-}" ] || { echo "缺少 GH_TOKEN 环境变量"; exit 1; }
[ -f "$DMG" ] || { echo "找不到 $DMG，先跑 build.sh"; exit 1; }

SHA=$(shasum -a 256 "$DMG" | cut -d' ' -f1)
SIZE=$(du -h "$DMG" | cut -f1 | tr -d ' ')
echo "==> 发布 ${TAG}   ${SIZE}   sha256=${SHA:0:16}..."

python3 - "$VER" "$SHA" "${NEWWIN_CHANGES:-}" <<'PY'
import json, sys
ver, sha = sys.argv[1], sys.argv[2]
changes = sys.argv[3].strip() if len(sys.argv) > 3 else ""
lines = []
if changes:
    lines += ["## 本次更新", "", changes, ""]
lines += [
    "## 安装", "",
    "1. 下载 `NewWin-%s.dmg`，双击打开，把 NewWin 拖进「应用程序」（不要直接在安装包里双击运行：授权、开机自启和自动更新要求 App 在「应用程序」里；误在安装包里打开时 NewWin 会弹窗提醒并帮你打开「应用程序」文件夹）" % ver,
    "2. **首次打开会被系统拦截（自签名软件未做 Apple 公证，属正常现象）**：弹窗点「完成」→ 打开 **系统设置 → 隐私与安全性** → 拉到最下面点「已阻止 NewWin.app 使用」旁的 **「仍要打开」** → 输入开机密码 → 再点「仍要打开」",
    "3. 打开 NewWin 后按弹窗引导开启监听/控制权限：",
    "   - **macOS 27.3 及以上**：弹窗点「打开系统设置…」→ `隐私与安全性 → 系统与 App 保护覆盖` → 点左下角「+」选「应用程序」里的 NewWin → 点 **「覆盖系统保护」**（不要点「选取 App」）→ 红色风险说明逐项确认 → 点 **「允许系统与 App 保护覆盖」** 并验证密码/触控 ID → **回到 NewWin 设置窗口点「重新打开 NewWin」才生效**",
    "   - **macOS 27.0–27.2 及更早**：在 `隐私与安全性 → 辅助功能` 里打开 NewWin 的开关（没有就点「+」添加）",
    "4. 第一次点 Dock 上的访达图标时，系统会问「是否允许 NewWin 控制访达」→ 点「允许」",
    "5. 开机自动启动默认已自动开启（系统设置 → 通用 → 登录项与扩展 → 登录时打开 里有 NewWin），重启后自动在后台待命；被系统阻止时软件会主动弹窗，点「打开登录项设置…」允许即可",
    "6. DMG 里附有《安装说明（首次打开必看）.txt》，可以一起发给用户",
    "",
    "## 校验", "", "```", "SHA-256: %s" % sha, "```", "",
    "## 卸载", "",
    "NewWin 是后台常驻程序，**只把 App 拖进废纸篓不会结束进程**。正确顺序：① 设置窗口点「退出 NewWin」（或菜单栏图标 →「退出 NewWin」）→ ② 再把 `NewWin.app` 拖到废纸篓 → ③ `系统设置 → 通用 → 登录项与扩展` 里移除 NewWin 条目。",
    "",
    "开发者：大脑袋饭同学 · 反馈邮箱：fancg0324@gmail.com",
]
json.dump({"tag_name": "v%s" % ver, "name": "NewWin %s" % ver, "body": "\n".join(lines),
           "draft": False, "prerelease": False},
          open('/tmp/newwin-rel.json', 'w'), ensure_ascii=False)
PY

REL_ID=$(curl -sS --max-time 60 -X POST \
  -H "Authorization: Bearer $GH_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  -H "Content-Type: application/json" \
  "https://api.github.com/repos/$OWNER/$REPO/releases" \
  --data-binary @/tmp/newwin-rel.json \
  | python3 -c "import sys,json;d=json.load(sys.stdin);print(d.get('id') or '')")

[ -n "$REL_ID" ] || { echo "创建 Release 失败（可能该 tag 已存在）"; exit 1; }
echo "==> Release id=${REL_ID}，上传 DMG"

# 上传要重试，而且必须核对 state=uploaded / size 非空。
UPLOAD_OK=0
for attempt in 1 2 3; do
  curl -sS --http1.1 --max-time 600 -X POST \
    -H "Authorization: Bearer $GH_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    -H "Content-Type: application/octet-stream" \
    --data-binary @"$DMG" \
    "https://uploads.github.com/repos/$OWNER/$REPO/releases/$REL_ID/assets?name=$(basename "$DMG")" \
    -o /tmp/newwin-asset.json || true

  if python3 - <<'PY'
import json, sys
try:
    d = json.load(open('/tmp/newwin-asset.json'))
except Exception:
    sys.exit(1)
ok = d.get('state') == 'uploaded' and d.get('size')
print('==> 资产:', d.get('name'), d.get('size'), d.get('state'))
print('==> 校验:', d.get('digest', '(无)'))
print('==> 下载:', d.get('browser_download_url'))
sys.exit(0 if ok else 1)
PY
  then UPLOAD_OK=1; break; fi
  echo "（第 $attempt 次上传没成功，5 秒后重试）"
  sleep 5
done

[ "$UPLOAD_OK" = "1" ] || { echo "!! DMG 上传失败：Release 已建但没有安装包，请删掉该 Release 重发"; exit 1; }

echo "==> 完成。发布地址 https://github.com/${OWNER}/${REPO}/releases/latest"
