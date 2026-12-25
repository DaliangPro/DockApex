#!/bin/bash
set -u

# 从 Finder 双击即可使用；恢复不依赖主应用界面或辅助功能权限。
dockfolders_root="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
dockfolders_main="$dockfolders_root/build/DockFolders.app/Contents/MacOS/DockFolders"
dockfolders_restore_agent="$dockfolders_root/build/DockFolders.app/Contents/Resources/DockRestoreAgent"
dockfolders_legacy_status=69
dockfolders_region_status=69

printf '\n第一步：正常退出主应用……\n'
# 窗口列表子进程用的是同一个程序、带启动参数，主应用退出时它自己会退出，不算在内。
dockfolders_running() { /usr/bin/pgrep -f "^$dockfolders_main\$" >/dev/null; }
dockfolders_quit_status=0
if dockfolders_running; then
  /usr/bin/osascript -e 'tell application id "io.daliang.dockfolders" to quit' >/dev/null 2>&1
  for ((dockfolders_wait = 0; dockfolders_wait < 100; dockfolders_wait++)); do
    dockfolders_running || break
    sleep 0.1
  done
  if dockfolders_running; then
    dockfolders_quit_status=75
    printf '等待主应用正常退出超过 10 秒，没有强制结束它。请在“活动监视器”里强制退出后再试。\n'
  fi
fi

printf '\n第二步：条件恢复本工具登记的系统预留区……\n'
if [[ -x "$dockfolders_restore_agent" ]]; then
  "$dockfolders_restore_agent" --restore-region --data-directory "$dockfolders_root/Data"
  dockfolders_region_status=$?
fi

printf '\n第三步：检查系统 Dock 隐藏配置……\n'
if [[ -x "$dockfolders_restore_agent" ]]; then
  "$dockfolders_restore_agent" --restore --data-directory "$dockfolders_root/Data"
  dockfolders_legacy_status=$?
else
  printf '找不到可执行的旧配置恢复程序：\n%s\n' "$dockfolders_restore_agent"
fi

if [[ "$dockfolders_quit_status" -eq 0 && "$dockfolders_region_status" -eq 0 && "$dockfolders_legacy_status" -eq 0 ]]; then
  dockfolders_restore_status=0
  printf '\n恢复检查均已完成；具体恢复结果以上方核对为准。\n'
else
  dockfolders_restore_status="$dockfolders_quit_status"
  if [[ "$dockfolders_restore_status" -eq 0 ]]; then dockfolders_restore_status="$dockfolders_legacy_status"; fi
  if [[ "$dockfolders_restore_status" -eq 0 ]]; then dockfolders_restore_status="$dockfolders_region_status"; fi
  printf '\n恢复尚未全部完成：退出主应用 %s；系统预留区 %s；隐藏配置 %s。\n' "$dockfolders_quit_status" "$dockfolders_region_status" "$dockfolders_legacy_status"
fi
printf '\n隐藏配置备份：%s\n' "$dockfolders_root/Data/NativeDockRecovery"
printf '恢复记录和备份均会保留，不会删除分组数据。\n'

if [[ -t 0 ]]; then
  printf '\n按回车键关闭此恢复入口。'
  IFS= read -r dockfolders_restore_enter || true
fi
exit "$dockfolders_restore_status"
