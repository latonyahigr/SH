(
set -eu
if [ "$#" -gt 1 ]; then
    printf '用法：bash install-changeqq.sh [网站根目录]\n' >&2
    exit 1
fi
site_root=${1:-/www/wwwroot/wpk2.com/b2.com_7DjkG}
umask 077
staged=$(mktemp /usr/local/bin/.changeqq.XXXXXX)
trap 'rm -f -- "$staged"' EXIT
cat > "$staged" <<'PY'
#!/usr/bin/env python3
import argparse
import fcntl
import os
from pathlib import Path
import re
import shutil
import tempfile

ROOT = Path(__CHANGEQQ_SITE_ROOT__)
FILES = (ROOT / "static/js/kefu.js", ROOT / "index.html")
BACKUPS = Path("/root/changeqq-backups")
NUMBER = re.compile(r"[1-9][0-9]{4,11}")
LABEL = re.compile(r"客服\s*QQ\s*号\s*[:：]", re.IGNORECASE)
FIELD = re.compile(
    r"\s*([0-9]+)(?:\s|\\[nrt]|&nbsp;)*"
    r"<button\b([^<>]*)>",
    re.IGNORECASE,
)
ATTRIBUTE = re.compile(
    r"""([^\s=/"'<>\\]+)\s*=\s*(?P<quote>\\?["'])(?P<value>.*?)(?P=quote)""",
    re.DOTALL,
)


def scan(source, path):
    spans = []
    numbers = set()
    for label in LABEL.finditer(source):
        line = source.count("\n", 0, label.start()) + 1
        field = FIELD.match(source, label.end())
        if field is None:
            raise ValueError(f"{path.name}:{line} 无法识别 QQ 显示值及紧邻按钮")
        attrs = {}
        for attribute in ATTRIBUTE.finditer(field[2]):
            attrs.setdefault(attribute[1].lower(), []).append(attribute)
        copies = attrs.get("data-copy", [])
        classes = attrs.get("class", [])
        if len(copies) != 1 or len(classes) != 1 or "copy-btn" not in classes[0]["value"].split():
            raise ValueError(f"{path.name}:{line} 无法确认 QQ 复制按钮")
        copy = copies[0]
        if not NUMBER.fullmatch(field[1]) or field[1] != copy["value"]:
            raise ValueError(f"{path.name}:{line} QQ 号码无效或显示与复制值不一致")
        offset = field.start(2)
        spans.extend((field.span(1), (offset + copy.start("value"), offset + copy.end("value"))))
        numbers.add(field[1])
    return spans, numbers


def stage(path, data):
    fd, name = tempfile.mkstemp(prefix=".changeqq-", dir=path.parent)
    temp = Path(name)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stat = path.stat()
            os.fchown(stream.fileno(), stat.st_uid, stat.st_gid)
            shutil.copystat(path, temp)
            stream.flush()
            os.fsync(stream.fileno())
        return temp
    except BaseException:
        temp.unlink()
        raise


def run(check):
    originals = {}
    spans_by_path = {}
    numbers = set()
    for path in FILES:
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"无法读取普通文件 {path}")
        originals[path] = path.read_bytes()
        spans, found = scan(originals[path].decode("utf-8"), path)
        spans_by_path[path] = spans
        numbers.update(found)
        print(f"{path.name}：{len(spans) // 2} 组 QQ")
    if len(numbers) != 1:
        raise ValueError("未找到客服 QQ，或各处 QQ 号码不同")
    old = numbers.pop()
    print(f"当前客服 QQ：{old}")
    if check:
        return
    new = input("请输入新 QQ 号：").strip()
    if not NUMBER.fullmatch(new):
        raise ValueError("请输入 5 至 12 位数字，首位不能为 0")
    if new == old:
        print("QQ 号没有变化")
        return
    if input(f"确认将 {old} 改为 {new}？输入 y：").strip().lower() != "y":
        print("已取消")
        return

    updates = {}
    for path, spans in spans_by_path.items():
        if not spans:
            continue
        source = originals[path].decode("utf-8")
        for start, end in reversed(spans):
            source = source[:start] + new + source[end:]
        result, found = scan(source, path)
        if len(result) != len(spans) or found != {new}:
            raise ValueError(f"{path.name} 的修改结果校验失败")
        updates[path] = source.encode("utf-8")

    backup = Path(tempfile.mkdtemp(prefix="qq-", dir=BACKUPS))
    staged = {}
    replaced = []
    try:
        for path, data in updates.items():
            destination = backup / path.relative_to(ROOT)
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(originals[path])
            staged[path] = stage(path, data)
        for path, original in originals.items():
            if path.is_symlink() or path.read_bytes() != original:
                raise ValueError(f"{path.name} 在检查后发生变化，请重试")
        for path, temp in staged.items():
            os.replace(temp, path)
            replaced.append(path)
        for path, data in updates.items():
            if path.read_bytes() != data:
                raise ValueError(f"{path.name} 写入校验失败")
    except BaseException:
        for path in reversed(replaced):
            try:
                if path.is_symlink() or path.read_bytes() != updates[path]:
                    raise ValueError("文件已被其他程序修改")
                temp = stage(path, originals[path])
                try:
                    os.replace(temp, path)
                finally:
                    temp.unlink(missing_ok=True)
            except (OSError, ValueError) as error:
                print(f"无法自动恢复 {path}：{error}")
        print(f"备份目录：{backup}")
        raise
    finally:
        for temp in staged.values():
            temp.unlink(missing_ok=True)
    print(f"已更新 {sum(len(v) for v in spans_by_path.values()) // 2} 组客服 QQ")
    print(f"备份目录：{backup}")


def main():
    parser = argparse.ArgumentParser(description="更新客服 QQ 显示值和复制值")
    parser.add_argument("--check", action="store_true", help="只读取并检查当前 QQ 字段")
    options = parser.parse_args()
    if os.geteuid() != 0:
        raise SystemExit("请使用 root 运行")
    os.umask(0o077)
    try:
        if options.check:
            run(check=True)
        else:
            BACKUPS.mkdir(exist_ok=True, mode=0o700)
            with (BACKUPS / ".lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                run(check=False)
    except (OSError, ValueError, EOFError, KeyboardInterrupt) as error:
        raise SystemExit(f"错误：{error or '操作已中断'}") from None


if __name__ == "__main__":
    main()
PY
python3 - "$staged" "$site_root" <<'CONFIG'
from pathlib import Path
import sys

script = Path(sys.argv[1])
root = Path(sys.argv[2])
if not root.is_absolute():
    raise SystemExit("错误：请输入网站根目录的绝对路径")
source = script.read_text(encoding="utf-8")
script.write_text(source.replace("__CHANGEQQ_SITE_ROOT__", repr(str(root)), 1), encoding="utf-8")
CONFIG
chmod 700 "$staged"
"$staged" --check
if [ -e /usr/local/bin/changeqq ]; then
    mkdir -p /root/changeqq-backups
    previous=$(mktemp /root/changeqq-backups/changeqq.previous.XXXXXX)
    cp -p -- /usr/local/bin/changeqq "$previous"
    printf '旧命令备份：%s\n' "$previous"
fi
mv -fT -- "$staged" /usr/local/bin/changeqq
printf '安装完成。运行 changeqq 可修改，运行 changeqq --check 可检查。\n'
)

# 部署说明
# 1. 在新 VPS 的 root 终端确认已安装 Bash 和 Python 3.8 或更高版本。
# 2. 默认站点目录为 /www/wwwroot/wpk2.com/b2.com_7DjkG。
# 3. 执行 bash install-changeqq.sh "/实际网站根目录"。该目录须包含 index.html 和 static/js/kefu.js。
#    省略路径时使用默认目录。安装前会检查网站文件，安装只写入命令及旧命令备份。
# 4. 执行 changeqq --check 查看当前 QQ 和匹配组数。
# 5. 执行 changeqq，输入新 QQ 并输入 y 确认。修改前的网站文件保存在 /root/changeqq-backups/。
# 6. 再执行 changeqq --check，然后刷新网站，核对客服窗口显示的号码和复制出来的号码。
