#!/bin/bash
#
# 微信文章整理助手 - 自动处理服务
#

BASE_DIR="${WECHAT_AGENT_DIR:-/root/wechat-agent}"
INBOX_DIR="$BASE_DIR/inbox"
PROCESSED_DIR="$BASE_DIR/processed"
DB_FILE="$BASE_DIR/data/articles.db"
WEBHOOK_URL="${WEBHOOK_URL:-http://localhost:3001}"
TOKEN="${WEBHOOK_TOKEN:?请设置 WEBHOOK_TOKEN 环境变量}"

mkdir -p "$PROCESSED_DIR" "$BASE_DIR/data"

log() { echo "[$(date '+%H:%M:%S')] $1"; }

send_reply() {
    # 所有回复加 > 前缀，用于识别和过滤自己的消息
    local msg="> $1"
    curl -s -X POST "$WEBHOOK_URL/webhook/msg/v2?token=$TOKEN" \
        -H "Content-Type: application/json" \
        -d "{\"to\": \"文件传输助手\", \"data\": {\"content\": $(echo "$msg" | jq -Rs .)}}" > /dev/null
}

handle_command() {
    local cmd="$1"
    log "命令: $cmd"

    case "$cmd" in
        "#今日"|"今日"|"#brief"|"brief"|"jt"|"jr")
            # 使用 SQLite 的 date('now') 保持一致
            local articles=$(sqlite3 "$DB_FILE" "SELECT title, summary, category, stars FROM articles WHERE date(created_at)=date('now') ORDER BY id DESC LIMIT 10;" 2>/dev/null)
            if [ -z "$articles" ]; then
                send_reply "暂无今日收藏"
            else
                local count=$(sqlite3 "$DB_FILE" "SELECT COUNT(*) FROM articles WHERE date(created_at)=date('now');" 2>/dev/null)
                local reply="[今日${count}篇]
"
                local i=1
                while IFS='|' read -r title summary category stars; do
                    reply+="
${i}. ${title}
${summary:0:60}"
                    i=$((i+1))
                done <<< "$articles"
                send_reply "$reply"
            fi
            ;;

        "#本周"|"本周"|"bz")
            local total=$(sqlite3 "$DB_FILE" "SELECT COUNT(*) FROM articles WHERE created_at >= datetime('now', '-7 days');" 2>/dev/null)
            local cats=$(sqlite3 "$DB_FILE" "SELECT category || ':' || COUNT(*) FROM articles WHERE created_at >= datetime('now', '-7 days') GROUP BY category;" 2>/dev/null | tr '\n' ' ')
            local top=$(sqlite3 "$DB_FILE" "SELECT title FROM articles WHERE created_at >= datetime('now', '-7 days') AND stars >= 4 ORDER BY stars DESC LIMIT 3;" 2>/dev/null)

            local reply="[本周${total:-0}篇] ${cats}
"
            if [ -n "$top" ]; then
                reply+="
重点:"
                while read -r title; do
                    reply+="
· ${title}"
                done <<< "$top"
            fi
            send_reply "$reply"
            ;;

        \#搜*|搜*)
            local keyword="${cmd#*搜}"
            keyword="${keyword# }"
            if [ -z "$keyword" ]; then
                send_reply "用法: #搜 关键词"
            else
                local results=$(sqlite3 "$DB_FILE" "SELECT title FROM articles WHERE title LIKE '%$keyword%' OR summary LIKE '%$keyword%' OR keywords LIKE '%$keyword%' ORDER BY id DESC LIMIT 5;" 2>/dev/null)
                if [ -z "$results" ]; then
                    send_reply "未找到「$keyword」"
                else
                    local reply="搜索「$keyword」:"
                    local i=1
                    while read -r title; do
                        reply+="
${i}. ${title}"
                        i=$((i+1))
                    done <<< "$results"
                    send_reply "$reply"
                fi
            fi
            ;;

        "#帮助"|"帮助"|"#h"|"?"|"h")
            send_reply "命令:
今日 - 今日简报
本周 - 本周汇总
#搜 词 - 搜索
转发文章自动整理"
            ;;

        *)
            return 1
            ;;
    esac
    return 0
}

process_message() {
    local msg_file="$1"
    local msg_type=$(jq -r '.type' "$msg_file")
    local content=$(jq -r '.content' "$msg_file")
    local to_id=$(jq -r '.source.to.payload.id // ""' "$msg_file")

    # 只处理发给文件传输助手的消息
    if [ "$to_id" != "filehelper" ]; then
        rm -f "$msg_file"
        return
    fi

    # 忽略自己的回复（所有回复都以 > 开头）
    if [[ "$content" == ">"* ]]; then
        rm -f "$msg_file"
        return
    fi

    # 处理命令
    if [ "$msg_type" = "text" ]; then
        if ! handle_command "$content"; then
            # 不是命令，当作问题回答
            if [ ${#content} -gt 1 ] && [ ${#content} -lt 500 ]; then
                log "问答: ${content:0:30}"
                local answer=$(echo "你是一个简洁的助手。用户问：$content
请用不超过50个中文字简短回答。如需查询最新信息可使用搜索。" | timeout 45 claude -p --output-format text --allowedTools 'mcp__puppeteer__*,WebSearch' 2>/dev/null | tr '\n' ' ' | head -c 200)
                [ -n "$answer" ] && send_reply "$answer"
            fi
        fi
        rm -f "$msg_file"
        return
    fi

    # 处理图片
    if [ "$msg_type" = "file" ] || [ "$msg_type" = "image" ] || [ "$msg_type" = "attachment" ]; then
        log "图片: $msg_type"
        # 获取图片URL
        local img_url=$(echo "$content" | jq -r '.url // .thumbUrl // empty' 2>/dev/null)
        [ -z "$img_url" ] && img_url="$content"

        if [[ "$img_url" == http* ]]; then
            log "下载图片: ${img_url:0:50}"
            local img_file="/tmp/wx_img_$$.jpg"
            curl -s -o "$img_file" "$img_url" 2>/dev/null

            if [ -f "$img_file" ] && [ -s "$img_file" ]; then
                local desc=$(echo "30字内描述这张图片的主要内容" | timeout 30 claude -p "$img_file" --output-format text 2>/dev/null | head -1)
                [ -n "$desc" ] && send_reply "$desc"
                rm -f "$img_file"
            fi
        fi
        mv "$msg_file" "$PROCESSED_DIR/"
        return
    fi

    # unknown 类型且内容为空（通常是图片）
    if [ "$msg_type" = "unknown" ] && [ -z "$content" ]; then
        send_reply "个人Agent即将支持图片识别"
        rm -f "$msg_file"
        return
    fi

    # 只处理文章链接
    if [ "$msg_type" != "urlLink" ]; then
        log "跳过类型: $msg_type"
        rm -f "$msg_file"
        return
    fi

    local title=$(echo "$content" | jq -r '.title // "未知"')
    local desc=$(echo "$content" | jq -r '.description // ""')
    local url=$(echo "$content" | jq -r '.url // ""')

    log "处理: ${title:0:30}"

    # Claude 处理
    local prompt="整理文章，返回JSON:
标题: $title
描述: $desc
格式: {\"summary\":\"一句话核心观点\",\"keywords\":[\"词1\",\"词2\"],\"category\":\"AI/科技/商业/投资/生活\",\"stars\":3}"

    local result=$(echo "$prompt" | timeout 60 claude -p --output-format text 2>/dev/null)
    # 提取 JSON（去掉 markdown 代码块标记）
    local json=$(echo "$result" | sed 's/```json//g; s/```//g' | tr -d '\n' | grep -oE '\{[^}]+\}' | head -1)

    if [ -z "$json" ]; then
        log "处理失败"
        mv "$msg_file" "$PROCESSED_DIR/"
        return
    fi

    local summary=$(echo "$json" | jq -r '.summary // "无"')
    local keywords=$(echo "$json" | jq -r '.keywords | join("/") // ""')
    local category=$(echo "$json" | jq -r '.category // "其他"')
    local stars=$(echo "$json" | jq -r '.stars // 3')

    # 存数据库
    sqlite3 "$DB_FILE" "CREATE TABLE IF NOT EXISTS articles (id INTEGER PRIMARY KEY, title TEXT, url TEXT, summary TEXT, keywords TEXT, category TEXT, stars INTEGER, created_at DATETIME DEFAULT CURRENT_TIMESTAMP);"
    sqlite3 "$DB_FILE" "INSERT INTO articles (title, url, summary, keywords, category, stars) VALUES ('$(echo "$title" | sed "s/'/''/g")', '$url', '$(echo "$summary" | sed "s/'/''/g")', '$keywords', '$category', $stars);"

    # 精简回复
    local star_mark=""
    [ "$stars" -ge 4 ] && star_mark=" ★"
    send_reply "收藏成功${star_mark}
${summary}
#${category} ${keywords}"

    log "完成: ${title:0:20}"
    mv "$msg_file" "$PROCESSED_DIR/"
}

log "服务启动"

while true; do
    for f in "$INBOX_DIR"/*.json; do
        [ -f "$f" ] && process_message "$f"
    done
    sleep 3
done
