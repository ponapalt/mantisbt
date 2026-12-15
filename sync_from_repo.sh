#!/usr/bin/env bash
#
# sync_from_repo.sh - リポジトリを取得(clone/pull)し、デプロイ先より新しいファイルだけ上書きコピーする(mantisbt 版)
#
# 使い方:
#   Mantis を置いているディレクトリ(ルート)に cd してから実行する。
#     cd /path/to/mantis && /path/to/sync_from_repo.sh
#   ./sync_from_repo.sh -n     # 何も書き換えず、何がコピーされるかだけ表示(dry-run)
#   ./sync_from_repo.sh -y     # ASK_PATHS の問い合わせに、すべて yes と答える(cron など端末が無いとき用)
#
# 環境変数(省略可):
#   REPO_URL  取得元                 既定: https://github.com/ponapalt/mantisbt.git
#   DEST      デプロイ先のルート     既定: スクリプトを実行したカレントディレクトリ
#   REPO      チェックアウト先       既定: $DEST の親ディレクトリの mantisbt_repo
#             (ghosts 版の ghosts_repo や、デプロイ先そのものと重ならない場所)
#   TARGETS   コピー対象のパス(空白区切り。ディレクトリ名またはファイル名)  既定: 空 = リポジトリ全体
#             ルート直下のファイル(*.php など)も含めて対象にする
#   EXCLUDE   常にコピーしないパス(空白区切り。ディレクトリ名またはファイル名)
#             既定: "docbook doc tests build .github"
#   ASK_PATHS コピーするかを問い合わせるパス(空白区切り)  既定: "admin"
#             今回の git pull で取り込んだコミットが、そのパス以下のファイルを追加・変更していたときだけ聞く。
#             (普段はデプロイ先から消して運用するパス向け。デプロイ先に無くても、取り込みに変更が無ければ
#              何も聞かず、何も報告せず、コピーもしない。新規clone・新しいコミット無しのときも聞かない)
#             聞くときは該当ファイルを一覧で見せ、まとめて y/N を聞く(端末から入力。端末が無ければ見送る)
#             EXCLUDE に当たるパスは、問い合わせずコピーしない
#   COMPOSER_INSTALL  0 にすると、更新があっても composer install をしない  既定: 1
#   COMPOSER          composer のコマンド  既定: composer
#   COMPOSER_ARGS     composer install に渡す引数  既定: "--no-dev --optimize-autoloader"
#   FORCE_RESET       0 にすると、早送りできないとき(upstream が rebase / force push された等)に
#                     upstream へ合わせず、エラーで止める  既定: 1(REPO を upstream に reset --hard する)
#
# プライベートリポジトリを読み取り専用で取得する(デプロイキー):
#   このリポジトリ1つだけに効く、読み取り専用のSSH鍵を使う。スクリプトの変更は要らない
#   (git clone / git pull がSSH経由になるだけ)。
#   1. サーバー(デプロイするユーザー)で鍵を作る
#        ssh-keygen -t ed25519 -f ~/.ssh/mantisbt_deploy -N "" -C "mantisbt-deploy"
#   2. GitHubの ponapalt/mantisbt → Settings → Deploy keys → Add deploy key に
#      ~/.ssh/mantisbt_deploy.pub を貼る。「Allow write access」は付けない
#   3. ~/.ssh/config に次を書く(ghosts 版の鍵と共存させるなら Host の別名を使う)
#        Host github-mantisbt
#            HostName github.com
#            IdentityFile ~/.ssh/mantisbt_deploy
#            IdentitiesOnly yes
#   4. SSH形式のURLを指定して実行する
#        REPO_URL=git@github-mantisbt:ponapalt/mantisbt.git ./sync_from_repo.sh
#      (clone後は .git/config に remote が残るので、以後は REPO_URL なしでもpullできる)
#
# 「新しい」の判定:
#   チェックアウトしたファイルの mtime は取得した時刻になり比較に使えないため、
#   そのファイルを最後に変更したコミットの時刻(committer date)を使う。
#   - デプロイ先に無い                         → コピー
#   - 内容が同じ                               → 何もしない
#   - 内容が違い、コミット時刻 > デプロイ先の mtime → 上書きコピー(mtimeはコミット時刻に揃える)
#   - 内容が違い、デプロイ先の mtime >= コミット時刻 → サーバー側が新しいのでコピーしない(報告もしない)
#   1件でも新規・更新があれば、最後に DEST で composer install を実行する(vendor/ は git 管理外のため)。
#   リポジトリに無いファイル(config/ 、vendor/ 等)には触らない。削除もしない。
#
# 取得の方針: REPO は取得専用のミラー。git fetch のあと早送りで取り込み、早送りできない場合
#   (upstream の rebase / force push)は upstream に reset --hard で合わせる。REPO で手元の変更や
#   コミットはしないこと(作業ツリーに変更があるときは、reset せずエラーで止まる)。
#   rebase で committer date が変わっても、内容が同じファイルは何もしないので影響しない。

set -u -o pipefail

REPO_URL=${REPO_URL:-https://github.com/ponapalt/mantisbt.git}
DEST=${DEST:-$PWD}
TARGETS=${TARGETS:-}
EXCLUDE=${EXCLUDE-docbook doc tests build .github}
ASK_PATHS=${ASK_PATHS-admin}
ASSUME_YES=0
COMPOSER_INSTALL=${COMPOSER_INSTALL:-1}
COMPOSER=${COMPOSER:-composer}
COMPOSER_ARGS=${COMPOSER_ARGS:---no-dev --optimize-autoloader}
FORCE_RESET=${FORCE_RESET:-1}
DRY_RUN=0

while getopts "nyh" opt; do
    case "$opt" in
        n) DRY_RUN=1 ;;
        y) ASSUME_YES=1 ;;
        h) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "usage: $0 [-n] [-y]" >&2; exit 2 ;;
    esac
done

die() { echo "エラー: $*" >&2; exit 1; }

# --- BSD / GNU の差を吸収 ---------------------------------------------------
case "$(uname -s)" in
    FreeBSD|OpenBSD|NetBSD|DragonFly|Darwin) BSD=1 ;;
    *) BSD=0 ;;
esac

file_mtime() {
    if [ "$BSD" = 1 ]; then stat -f %m "$1"; else stat -c %Y "$1"; fi
}
file_mode() {
    if [ "$BSD" = 1 ]; then stat -f %Lp "$1"; else stat -c %a "$1"; fi
}
# epoch秒 → touch -t 用の YYYYMMDDhhmm.SS(ローカル時刻)
epoch_to_touch() {
    if [ "$BSD" = 1 ]; then date -r "$1" +%Y%m%d%H%M.%S; else date -d "@$1" +%Y%m%d%H%M.%S; fi
}

command -v git >/dev/null 2>&1 || die "git が見つかりません (pkg install git)"
[ -d "$DEST" ] || die "デプロイ先 $DEST がありません"
DEST=$(cd "$DEST" && pwd -P) || die "デプロイ先 $DEST に移動できません"

# チェックアウト先の既定値: デプロイ先の親ディレクトリの mantisbt_repo
# (デプロイ先の中に置くと、リポジトリの全ファイルがデプロイ先に二重に見えてしまう)
REPO=${REPO:-$(dirname "$DEST")/mantisbt_repo}

# チェックアウト先とデプロイ先が重なっていないことを確認する
case "$REPO/" in
    "$DEST"/*) die "チェックアウト先 $REPO がデプロイ先 $DEST の中(または同じ場所)です。REPO を別の場所にしてください" ;;
esac
case "$DEST/" in
    "$REPO"/*) die "デプロイ先 $DEST がチェックアウト先 $REPO の中(または同じ場所)です。REPO を別の場所にしてください" ;;
esac

# --- 1. clone / pull -------------------------------------------------------
old_head=""
if [ -d "$REPO/.git" ]; then
    echo "== pull: $REPO"
    old_head=$(git -C "$REPO" rev-parse HEAD 2>/dev/null || true)
    git -C "$REPO" fetch || die "git fetch に失敗しました"
    if git -C "$REPO" merge --ff-only '@{u}' >/dev/null 2>&1; then
        :   # 通常の早送り(取り込み済みなら何も起きない)
    elif [ "$FORCE_RESET" = 0 ]; then
        die "早送りできません(upstream が rebase / force push された可能性)。FORCE_RESET=1 にするか、$REPO を確認してください"
    elif [ -n "$(git -C "$REPO" status --porcelain)" ]; then
        die "早送りできず、$REPO の作業ツリーに手元の変更があるため upstream に合わせられません。内容を確認してください"
    else
        # upstream が rebase / force push された場合。REPO は取得専用のミラーなので、upstream にそのまま合わせる
        echo "早送りできないため、upstream に合わせます: git reset --hard $(git -C "$REPO" rev-parse --short '@{u}')"
        git -C "$REPO" reset --hard '@{u}' || die "git reset --hard に失敗しました"
    fi
elif [ -e "$REPO" ]; then
    die "$REPO は存在しますが git のチェックアウトではありません"
else
    echo "== clone: $REPO_URL -> $REPO"
    # コミット時刻で新旧を判定するので、履歴が要る(--depth は使わない)
    git clone "$REPO_URL" "$REPO" || die "git clone に失敗しました"
fi

# --- 2. 比較してコピー -----------------------------------------------------
# $1 のパスが、空白区切りのリスト $2 のどれか(ファイルそのもの、またはディレクトリ配下)に当たるか
in_list() {
    local p=$1 t
    for t in $2; do
        t=${t%/}
        case "$p" in "$t"|"$t"/*) return 0 ;; esac
    done
    return 1
}

wanted() {
    if [ -n "$TARGETS" ]; then
        in_list "$1" "$TARGETS" || return 1
    fi
    if [ -n "$EXCLUDE" ]; then
        in_list "$1" "$EXCLUDE" && return 1
    fi
    return 0
}

# 今回の pull で取り込んだコミットが ASK_PATHS 以下で追加・変更したファイル(空なら問い合わせ対象なし)
ask_changed=""
if [ -n "$ASK_PATHS" ] && [ -n "$old_head" ]; then
    ask_changed=$(git -C "$REPO" -c core.quotepath=off diff --no-renames --name-only --diff-filter=ACMRT \
        "$old_head" HEAD 2>/dev/null) || ask_changed=""
fi

# $1 が ASK_PATHS のどれかの配下で、そのパスに今回の取り込みの変更があるか
ask_changed_for() {
    local p=$1 t c
    for t in $ASK_PATHS; do
        in_list "$p" "$t" || continue
        while IFS= read -r c; do
            [ -n "$c" ] && in_list "$c" "$t" && return 0
        done <<< "$ask_changed"
    done
    return 1
}

copy_file() { # src dst commit_epoch
    local src=$1 dst=$2 ct=$3 dir tmp mode
    # デプロイ先がシンボリックリンクなら、リンクを壊さず実体に書く
    if [ -L "$dst" ]; then
        dst=$(realpath "$dst") || return 1
    fi
    dir=$(dirname "$dst")
    mkdir -p "$dir" || return 1
    tmp=$(mktemp "$dir/.sync.XXXXXX") || return 1
    if [ -e "$dst" ]; then mode=$(file_mode "$dst"); else mode=644; fi
    if cp "$src" "$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$dst"; then
        touch -t "$(epoch_to_touch "$ct")" "$dst"
    else
        rm -f "$tmp"
        return 1
    fi
}

list=$(mktemp "${TMPDIR:-/tmp}/sync_from_repo.XXXXXX") || die "一時ファイルを作れません"
trap 'rm -f "$list"' EXIT

# 新しい順のログの先頭に出てきた時刻 = そのファイルを最後に変更したコミットの時刻
git -C "$REPO" -c core.quotepath=off log --no-renames --name-only --format='%x01%ct' \
    | awk '
        substr($0, 1, 1) == "\001" { t = substr($0, 2); next }
        $0 != "" && !($0 in seen)  { seen[$0] = 1; printf "%s\t%s\n", t, $0 }
    ' > "$list" || die "git log の解析に失敗しました"

n_new=0; n_upd=0; n_same=0; n_fail=0; n_skip=0
new_paths=""
upd_paths=""
fail_paths=""
skip_paths=""
ask_list=()          # 問い合わせ待ち: "action<TAB>commit_epoch<TAB>path"

# 1ファイルを反映する(dry-run なら予定を表示するだけ)。結果は n_* とパス一覧に積む
apply_one() { # action path ct
    local action=$1 path=$2 ct=$3
    if [ "$DRY_RUN" = 1 ]; then
        echo "[dry-run] $action: $path"
    elif copy_file "$REPO/$path" "$DEST/$path" "$ct"; then
        echo "$action: $path"
    else
        echo "失敗: $path" >&2
        n_fail=$((n_fail + 1))
        fail_paths="$fail_paths$path
"
        return
    fi
    if [ "$action" = 新規 ]; then
        n_new=$((n_new + 1)); new_paths="$new_paths$path
"
    else
        n_upd=$((n_upd + 1)); upd_paths="$upd_paths$path
"
    fi
}

while IFS=$'\t' read -r ct path; do
    wanted "$path" || continue
    src=$REPO/$path
    [ -f "$src" ] || continue          # 削除済みのファイル
    dst=$DEST/$path

    if [ ! -e "$dst" ]; then
        action=新規
    elif cmp -s "$src" "$dst"; then
        n_same=$((n_same + 1))
        continue
    else
        dm=$(file_mtime "$dst")
        if [ "$ct" -gt "$dm" ]; then
            action=更新
        else
            continue                   # サーバー側のほうが新しい: コピーせず、報告もしない
        fi
    fi

    if [ -n "$ASK_PATHS" ] && in_list "$path" "$ASK_PATHS"; then
        # 今回の取り込みで変更があったときだけ、あとでまとめて問い合わせる。無ければ黙って対象外
        if ask_changed_for "$path"; then
            ask_list+=("$action"$'\t'"$ct"$'\t'"$path")
        fi
        continue
    fi
    apply_one "$action" "$path" "$ct"
done < "$list"

# --- 2b. ASK_PATHS: コピーするか問い合わせる --------------------------------
if [ "${#ask_list[@]}" -gt 0 ]; then
    echo
    echo "== 確認が必要なファイル(ASK_PATHS: $ASK_PATHS): ${#ask_list[@]}件"
    for e in "${ask_list[@]}"; do
        IFS=$'\t' read -r a c p <<< "$e"
        echo "  $a: $p"
    done
    answer=n
    if [ "$DRY_RUN" = 1 ]; then
        echo "[dry-run] 実行時は、これらをコピーするか問い合わせます"
    elif [ "$ASSUME_YES" = 1 ]; then
        answer=y
        echo "-y 指定のため、コピーします"
    elif { : < /dev/tty; } 2>/dev/null; then
        printf 'これらをコピーしますか? [y/N] ' > /dev/tty
        read -r answer < /dev/tty || answer=n
    else
        echo "端末が無いため問い合わせできません。コピーせず見送ります(-y で許可できます)"
    fi
    case "$answer" in
        y|Y|yes|YES)
            for e in "${ask_list[@]}"; do
                IFS=$'\t' read -r a c p <<< "$e"
                apply_one "$a" "$p" "$c"
            done
            ;;
        *)
            for e in "${ask_list[@]}"; do
                IFS=$'\t' read -r a c p <<< "$e"
                n_skip=$((n_skip + 1)); skip_paths="$skip_paths$p ($a)
"
            done
            ;;
    esac
fi

# --- 3. composer install: 1件でも反映したら実行する -------------------------
# (vendor/ は git 管理外。composer.lock が変わっていなくても、コード更新後の autoload 再生成のため毎回実行する)
composer_status=skip
composer_rc=0
if [ $((n_new + n_upd)) -gt 0 ] && [ "$COMPOSER_INSTALL" != 0 ]; then
    if [ "$DRY_RUN" = 1 ]; then
        composer_status=dry
    elif [ ! -f "$DEST/composer.json" ]; then
        composer_status=nojson
    elif ! command -v "$COMPOSER" >/dev/null 2>&1; then
        composer_status=nocmd
        composer_rc=1
    else
        echo
        echo "== composer install: $DEST"
        # shellcheck disable=SC2086  # COMPOSER_ARGS は空白区切りで展開したい
        if (cd "$DEST" && "$COMPOSER" install $COMPOSER_ARGS --no-interaction); then
            composer_status=ok
        else
            composer_status=fail
            composer_rc=1
        fi
    fi
elif [ $((n_new + n_upd)) -gt 0 ]; then
    composer_status=off
fi

# --- 4. 報告 ---------------------------------------------------------------
echo
echo "== 結果: 新規 $n_new / 更新 $n_upd / 同一(変更なし) $n_same / 失敗 $n_fail / 見送り $n_skip$( [ "$DRY_RUN" = 1 ] && echo ' (dry-run: 実際には書き換えていません)' )"

echo
echo "================ 更新レポート$( [ "$DRY_RUN" = 1 ] && echo ' (dry-run: 以下は実行した場合の予定)' ) ================"
echo "実行日時: $(date '+%Y-%m-%d %H:%M:%S')"
echo "デプロイ先: $DEST"
echo "チェックアウト先: $REPO"
new_head=$(git -C "$REPO" rev-parse HEAD)
if [ -z "$old_head" ]; then
    echo "リポジトリ: 新規clone (HEAD $(git -C "$REPO" rev-parse --short HEAD))。直近のコミット:"
    git -C "$REPO" log -n 5 --format='  %h %ad %s' --date=format:'%Y-%m-%d %H:%M'
elif [ "$old_head" = "$new_head" ]; then
    echo "リポジトリ: 新しいコミットなし (HEAD $(git -C "$REPO" rev-parse --short HEAD))"
else
    echo "リポジトリ: $(git -C "$REPO" rev-parse --short "$old_head") -> $(git -C "$REPO" rev-parse --short HEAD) で取り込んだコミット:"
    git -C "$REPO" log --format='  %h %ad %s' --date=format:'%Y-%m-%d %H:%M' "$old_head..$new_head"
fi
print_group() { # 見出し 件数 パス一覧
    [ "$2" -gt 0 ] || return 0
    echo "$1 ($2件):"
    printf '%s' "$3" | sed 's/^/  /'
}
if [ $((n_new + n_upd + n_fail)) -eq 0 ]; then
    echo "デプロイ先に反映したファイル: なし"
else
    print_group "新規コピー" "$n_new" "$new_paths"
    print_group "更新(上書き)" "$n_upd" "$upd_paths"
    print_group "コピー失敗" "$n_fail" "$fail_paths"
fi
if [ "$DRY_RUN" = 0 ]; then
    print_group "見送り(問い合わせに y と答えなかった / 端末なし)" "$n_skip" "$skip_paths"
elif [ "${#ask_list[@]}" -gt 0 ]; then
    echo "問い合わせ対象(実行時に確認): ${#ask_list[@]}件"
fi
case "$composer_status" in
    ok)     echo "composer install: 成功 ($COMPOSER install $COMPOSER_ARGS)" ;;
    fail)   echo "composer install: 失敗。$DEST で手動実行して原因を確認してください" ;;
    nocmd)  echo "composer install: $COMPOSER が見つからないため実行できませんでした。COMPOSER=/path/to/composer.phar 等で指定するか、手動で実行してください" ;;
    nojson) echo "composer install: $DEST/composer.json が無いため行いません" ;;
    dry)    echo "composer install: 実行すると $DEST で $COMPOSER install $COMPOSER_ARGS を行います" ;;
    off)    echo "composer install: COMPOSER_INSTALL=0 のため行いません" ;;
esac
echo "======================================================================"

[ "$n_fail" -eq 0 ] && [ "$composer_rc" -eq 0 ] || exit 1
