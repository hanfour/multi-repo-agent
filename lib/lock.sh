#!/usr/bin/env bash
# 鎖檔的兩個基本動作，mra 裡每一把鎖都用這裡的版本。
#
# 不用 mkdir 當鎖：Ubuntu 26.04 預設的 mkdir 是 uutils 版，mkdirat 撞到 EEXIST
# 之後會再 stat 一次，看到是目錄就回 0，兩個行程同時 mkdir 會都拿到鎖（實測 8
# 個行程搶同一個路徑，300 次裡 72 次不只一個成功；GNU mkdir 0 次，#87）。
# macOS 預設沒有 flock 指令，所以也不用 flock。

# 建立鎖檔，路徑上已經有東西就失敗。noclobber 的重導向由 bash 自己用 O_EXCL
# 開檔，不經過任何外部指令，同時搶的行程只有一個建得成功。路徑上是目錄（舊版
# mra 留下的目錄鎖）時同樣失敗，所以舊鎖會被當成已經有人持有，交給呼叫端判斷
# 是不是陳舊。
mra_lock_create() { ( set -C; : > "$1" ) 2>/dev/null; }

# 印出路徑的 mtime（epoch 秒），查不到就回 1。
#
# `stat -f` 在兩個平台上意思相反：BSD／macOS 是「格式字串」，GNU／Linux 是
# 「檔案系統狀態」。所以 BSD 形式在 Linux 上不會乾淨地失敗，它會把整段檔案系統
# 資訊印到 stdout（開頭就是 `File: "..."`）之後才回非 0。呼叫端接著做
# `$(( now - mtime ))`，算術展開會把那段文字裡的 File 當成變數名，set -u 讓整個
# 行程當場中止。實測 Linux 上 build-corpus.sh 兩個行程並行時，20 列留存報告只
# 寫進 16 到 17 列。macOS 上 BSD 形式正確，所以本機永遠測不出來。
#
# GNU 形式放前面在兩個平台都安全：macOS 的 stat 直接拒絕 -c、什麼都不印。再加
# 一道純數字檢查，任何一種形式吐出非預期的東西都當成查不到而不是當成秒數。
mra_lock_mtime() {
  local out
  out="$(stat -c %Y "$1" 2>/dev/null)"
  case "$out" in ""|*[!0-9]*) ;; *) printf '%s' "$out"; return 0 ;; esac
  out="$(stat -f %m "$1" 2>/dev/null)"
  case "$out" in ""|*[!0-9]*) ;; *) printf '%s' "$out"; return 0 ;; esac
  return 1
}
