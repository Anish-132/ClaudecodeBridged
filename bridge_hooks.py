# bridge_hooks.py - ClaudeBridged: surface provider errors that happen AFTER a stream has started.
# Loaded by LiteLLM via config:  litellm_settings: callbacks: bridge_hooks.proxy_handler_instance
# Conservative on purpose: it only adds an Anthropic "error" event when the stream items are SSE text/bytes,
# message_start was seen, and no message_stop / error event was seen. Everything else passes through unchanged.
import json
import os
import re
import time

from litellm.integrations.custom_logger import CustomLogger


def _log(msg):
    try:
        base = os.path.dirname(os.path.abspath(__file__))
        with open(os.path.join(base, "hook.log"), "a", encoding="utf-8") as f:
            f.write(time.strftime("%H:%M:%S ") + msg + "\n")
    except Exception:
        pass


def _error_event(msg):
    low = msg.lower()
    if "429" in low or "rate" in low:
        etype = "rate_limit_error"
    elif "413" in low or "too large" in low:
        etype = "request_too_large"
    elif "overload" in low:
        etype = "overloaded_error"
    else:
        etype = "api_error"
    msg = re.sub(r"[A-Za-z0-9_\-]{32,}", "***", msg)[:300]
    body = {"type": "error", "error": {"type": etype, "message": "Provider error mid-stream: " + msg}}
    return "event: error\ndata: " + json.dumps(body) + "\n\n"


class BridgeHooks(CustomLogger):
    async def async_post_call_streaming_iterator_hook(self, user_api_key_dict, response, request_data):
        seen_start = False
        seen_stop = False
        text_kind = None
        types = set()
        count = 0
        err = None
        try:
            async for item in response:
                count += 1
                types.add(type(item).__name__)
                if isinstance(item, (bytes, str)):
                    text_kind = type(item)
                    t = item.decode("utf-8", "replace") if isinstance(item, bytes) else item
                    if "message_start" in t:
                        seen_start = True
                    if "message_stop" in t or "event: error" in t:
                        seen_stop = True
                yield item
        except Exception as e:
            err = e
        model = ""
        try:
            model = str(request_data.get("model", ""))
        except Exception:
            pass
        _log("stream model=%s items=%d types=%s start=%s stop=%s exc=%s"
             % (model, count, sorted(types), seen_start, seen_stop, type(err).__name__ if err else "none"))
        if text_kind is not None and seen_start and not seen_stop:
            ev = _error_event(str(err) if err else "upstream stream ended before message_stop")
            _log("appended error event for model=%s" % model)
            yield ev.encode("utf-8") if text_kind is bytes else ev
        elif err is not None:
            raise err


proxy_handler_instance = BridgeHooks()
