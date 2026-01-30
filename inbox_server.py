"""
微信消息收集服务 - 仅负责接收和存储，不调用 API
消息处理由 Claude Code 定时任务完成

支持模式：
1. 小号模式：主号转发给小号
2. 单号模式：转发给自己/文件传输助手
"""
import os
import json
import time
from datetime import datetime
from pathlib import Path
from fastapi import FastAPI, Form
from fastapi.responses import JSONResponse

# 目录配置
BASE_DIR = Path("/root/wechat-agent")
INBOX_DIR = BASE_DIR / "inbox"      # 待处理消息
PROCESSED_DIR = BASE_DIR / "processed"  # 已处理
OUTBOX_DIR = BASE_DIR / "outbox"    # 待发送回复

# 确保目录存在
INBOX_DIR.mkdir(exist_ok=True)
PROCESSED_DIR.mkdir(exist_ok=True)
OUTBOX_DIR.mkdir(exist_ok=True)

# 登录用户ID（启动后自动获取）
LOGGED_IN_USER = None

app = FastAPI()

@app.post("/webhook")
async def receive_message(
    type: str = Form(...),
    content: str = Form(""),
    source: str = Form("{}"),
    isMentioned: str = Form("0")
):
    """接收微信消息，存入 inbox 等待 Claude Code 处理"""
    global LOGGED_IN_USER

    try:
        source_data = json.loads(source)

        # 忽略群消息
        if source_data.get("room"):
            return {"success": True, "message": "ignored group"}

        # 获取发送者信息
        from_payload = source_data.get("from", {}).get("payload", {})
        from_user = from_payload.get("id", "unknown")
        from_name = from_payload.get("name", "")
        is_self = from_payload.get("self", False)

        # 获取接收者信息（用于判断发给谁）
        to_payload = source_data.get("to", {}).get("payload", {})
        to_user = to_payload.get("id", "")
        to_name = to_payload.get("name", "")

        # 记录登录用户
        if is_self and not LOGGED_IN_USER:
            LOGGED_IN_USER = from_user
            print(f"✓ 检测到登录用户: {from_name} ({from_user[:15]}...)")

        # 确定回复目标
        # 如果是发给文件传输助手的，回复也发到文件传输助手
        if to_user == "filehelper" or "filehelper" in to_user.lower():
            reply_to = "filehelper"
            print(f"📁 发给文件传输助手的消息")
        else:
            # 其他情况回复给发送者
            reply_to = from_user

        timestamp = int(time.time() * 1000)

        # 构造消息对象
        message = {
            "id": f"{timestamp}_{from_user[:8]}",
            "type": type,
            "content": content,
            "from_user": from_user,
            "from_name": from_name,
            "reply_to": reply_to,  # 回复目标
            "is_self": is_self,
            "source": source_data,
            "received_at": datetime.now().isoformat()
        }

        # 写入 inbox
        msg_file = INBOX_DIR / f"{message['id']}.json"
        msg_file.write_text(json.dumps(message, ensure_ascii=False, indent=2))

        print(f"✓ 收到消息: {type} from {from_user[:20]}... → {msg_file.name}")

        return {"success": True, "message_id": message["id"]}

    except Exception as e:
        print(f"✗ 接收失败: {e}")
        return JSONResponse(status_code=500, content={"error": str(e)})

@app.get("/inbox")
async def list_inbox():
    """查看待处理消息"""
    files = list(INBOX_DIR.glob("*.json"))
    return {"count": len(files), "files": [f.name for f in files]}

@app.get("/health")
async def health():
    return {"status": "ok", "inbox_count": len(list(INBOX_DIR.glob("*.json")))}

if __name__ == "__main__":
    import uvicorn
    print(f"收件箱目录: {INBOX_DIR}")
    uvicorn.run(app, host="0.0.0.0", port=8080)
