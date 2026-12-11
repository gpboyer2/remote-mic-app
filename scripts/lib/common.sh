#!/bin/zsh
# scripts/lib/common.sh —— scripts/ 下发布与构建脚本的公共工具库（唯一定义处）
#
# 收口原因：6 个脚本各自写了一份 cleanup()，都是「只删符合白名单模式的临时目录，
# 否则拒绝并告警」。复制粘贴的守卫逻辑一旦某处漏改，就可能删错路径。
# 组件化原则：这里只放与具体业务无关的通用能力，不放任何产品名、版本号、路径常量。
#
# 用法（zsh 脚本）：
#   source "${0:A:h:h}/lib/common.sh"
#   WORK_DIR="$(mktemp -d /private/tmp/mything.XXXXXX)"
#   trap 'safe_cleanup_dir "$WORK_DIR" "/private/tmp/mything.*" "work"' EXIT
#   # 或组合清理：先写自己的 cleanup() 做额外动作，再调用本函数。

# 校验路径是否匹配白名单 glob。匹配返回 0，否则告警并返回 1。
# 只判断、不删除：供「删除前必须先确认路径安全」的脚本自行决定中止策略。
assert_safe_path() {
  local target="${1:-}" pattern="${2:-}" label="${3:-path}"

  if [[ -z "$target" ]]; then
    print -u2 "refusing to clean empty $label path"
    return 1
  fi
  # zsh 的 case 里变量默认按字面量匹配，必须 ${~pattern} 强制按 glob 展开，
  # 否则 "/tmp/x.*" 会被当成字面字符串，永远匹配不上（实测踩过）。
  case "$target" in
    ${~pattern}) return 0 ;;
    *)
      print -u2 "refusing to clean unexpected $label path: $target"
      return 1
      ;;
  esac
}

# 安全删除临时目录：先经 assert_safe_path 校验，通过才删除。
# 任何一项不满足都不删并返回 1，绝不做 rm -rf / 或空路径删除。
# 参数：$1=待删路径  $2=白名单 glob 模式  $3=描述（仅用于告警文案）
safe_cleanup_dir() {
  local target="${1:-}" pattern="${2:-}" label="${3:-}"
  assert_safe_path "$target" "$pattern" "$label" || return 1
  /bin/rm -rf -- "$target"
  return 0
}
