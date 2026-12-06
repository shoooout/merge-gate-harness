#!/bin/bash
# GitHub Actions の if 式のうち、このリポジトリのワークフローが使う範囲だけを評価する。
# bash 3.2 で動く。対応するのは && || == != () startsWith 文字列 真偽値 プロパティ参照。

gha_skip() {
  local c
  while [ "$GHA_POS" -lt "$GHA_LEN" ]; do
    c=${GHA_EXPR:GHA_POS:1}
    case "$c" in
      [[:space:]]) GHA_POS=$((GHA_POS + 1)) ;;
      *) break ;;
    esac
  done
}

gha_looking_at() {
  gha_skip
  [ "${GHA_EXPR:GHA_POS:${#1}}" = "$1" ]
}

gha_consume() {
  gha_skip
  if [ "${GHA_EXPR:GHA_POS:${#1}}" != "$1" ]; then
    echo "式の評価に失敗: ${1} を期待した位置 ${GHA_POS}" >&2
    return 2
  fi
  GHA_POS=$((GHA_POS + ${#1}))
}

gha_ident_continues() {
  local c
  c=${GHA_EXPR:$((GHA_POS + $1)):1}
  case "$c" in
    [A-Za-z0-9_]) return 0 ;;
    *) return 1 ;;
  esac
}

gha_parse_or() {
  local left
  gha_parse_and || return
  while gha_looking_at '||'; do
    gha_consume '||' || return
    left=$GHA_VAL
    gha_parse_and || return
    if [ "$left" = true ] || [ "$GHA_VAL" = true ]; then
      GHA_VAL=true
    else
      GHA_VAL=false
    fi
  done
}

gha_parse_and() {
  local left
  gha_parse_cmp || return
  while gha_looking_at '&&'; do
    gha_consume '&&' || return
    left=$GHA_VAL
    gha_parse_cmp || return
    if [ "$left" = false ] || [ "$GHA_VAL" = false ]; then
      GHA_VAL=false
    else
      GHA_VAL=true
    fi
  done
}

gha_parse_cmp() {
  local op left right
  gha_parse_primary || return
  if gha_looking_at '=='; then
    op='=='
  elif gha_looking_at '!='; then
    op='!='
  else
    return 0
  fi
  gha_consume "$op" || return
  left=$GHA_VAL
  gha_parse_primary || return
  right=$GHA_VAL
  if [ "$left" = "$right" ]; then
    if [ "$op" = '==' ]; then
      GHA_VAL=true
    else
      GHA_VAL=false
    fi
  else
    if [ "$op" = '!=' ]; then
      GHA_VAL=true
    else
      GHA_VAL=false
    fi
  fi
}

gha_parse_primary() {
  local c
  gha_skip
  c=${GHA_EXPR:GHA_POS:1}
  if [ "$c" = '(' ]; then
    gha_consume '(' || return
    gha_parse_or || return
    gha_consume ')' || return
    return 0
  fi
  if [ "$c" = "'" ]; then
    gha_parse_string || return
    return 0
  fi
  if gha_looking_at 'startsWith('; then
    gha_parse_starts_with || return
    return 0
  fi
  if gha_looking_at 'true' && ! gha_ident_continues 4; then
    GHA_POS=$((GHA_POS + 4))
    GHA_VAL=true
    return 0
  fi
  if gha_looking_at 'false' && ! gha_ident_continues 5; then
    GHA_POS=$((GHA_POS + 5))
    GHA_VAL=false
    return 0
  fi
  gha_parse_path || return
}

gha_parse_string() {
  local raw c
  GHA_POS=$((GHA_POS + 1))
  raw=""
  while [ "$GHA_POS" -lt "$GHA_LEN" ]; do
    c=${GHA_EXPR:GHA_POS:1}
    GHA_POS=$((GHA_POS + 1))
    if [ "$c" = "'" ]; then
      GHA_VAL=$(jq -cn --arg s "$raw" '$s')
      return 0
    fi
    raw=$raw$c
  done
  echo "式の評価に失敗: 文字列が閉じられていない" >&2
  return 2
}

gha_parse_path() {
  local path c next
  gha_skip
  c=${GHA_EXPR:GHA_POS:1}
  case "$c" in
    [A-Za-z_]) ;;
    *)
      echo "式の評価に失敗: 値を期待した位置 ${GHA_POS}" >&2
      return 2
      ;;
  esac
  path=""
  while [ "$GHA_POS" -lt "$GHA_LEN" ]; do
    c=${GHA_EXPR:GHA_POS:1}
    case "$c" in
      [A-Za-z0-9_])
        path=$path$c
        GHA_POS=$((GHA_POS + 1))
        ;;
      .)
        next=${GHA_EXPR:$((GHA_POS + 1)):1}
        case "$next" in
          [A-Za-z_])
            path=$path.
            GHA_POS=$((GHA_POS + 1))
            ;;
          *) break ;;
        esac
        ;;
      *) break ;;
    esac
  done
  case "$path" in
    *[!A-Za-z0-9_.]*|"")
      echo "式の評価に失敗: プロパティ名が不正" >&2
      return 2
      ;;
  esac
  if ! GHA_VAL=$(jq -c ".$path" "$GHA_JSON"); then
    echo "式の評価に失敗: ${path} を読めない" >&2
    return 2
  fi
}

gha_parse_starts_with() {
  local hay needle hay_type hay_raw needle_raw n
  gha_consume 'startsWith' || return
  gha_consume '(' || return
  gha_parse_or || return
  hay=$GHA_VAL
  gha_consume ',' || return
  gha_parse_or || return
  needle=$GHA_VAL
  gha_consume ')' || return
  hay_type=$(jq -rn --argjson v "$hay" '$v | type')
  if [ "$hay_type" != string ]; then
    GHA_VAL=false
    return 0
  fi
  hay_raw=$(jq -rn --argjson v "$hay" '$v')
  needle_raw=$(jq -rn --argjson v "$needle" '$v')
  n=${#needle_raw}
  if [ "${hay_raw:0:n}" = "$needle_raw" ]; then
    GHA_VAL=true
  else
    GHA_VAL=false
  fi
}

# gha_eval <式> <JSON ファイル>: 結果の true または false を出力する。
gha_eval() {
  GHA_EXPR=$1
  GHA_JSON=$2
  GHA_POS=0
  GHA_LEN=${#GHA_EXPR}
  GHA_VAL=""
  gha_parse_or || return 2
  gha_skip
  if [ "$GHA_POS" -ne "$GHA_LEN" ]; then
    echo "式の評価に失敗: 位置 ${GHA_POS} 以降が余っている" >&2
    return 2
  fi
  printf '%s\n' "$GHA_VAL"
}
