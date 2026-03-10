package.path = package.path .. ";/usr/local/freeswitch/scripts/?.lua"
local config = require "config"
local json = require "json"

function execute_command(command)
    local handle = io.popen(command)
    local result = handle:read("*a")
    handle:close()
    return result
end

-- Webhook function to post events
function post_webhook(event_type, data)
    -- Add common fields to all events
    data.event = event_type
    data.callid = session:get_uuid()
    data.timestamp = os.time()

    -- Encode as flat structure (all fields at top level)
    local json_data = json.encode(data)

    -- Log events to FreeSWITCH logs if enabled in config
    if config.webhook_event_logging then
        freeswitch.consoleLog("info", "Event [" .. event_type .. "]: " .. json_data)
    end

    -- Only send webhook if URL is provided
    local webhook_url = session:getVariable("webhook_url")
    if not webhook_url or webhook_url == "" then
        if config.webhook_event_logging then
            freeswitch.consoleLog("info", "No webhook_url configured, event logged only")
        end
        return  -- No webhook URL, just log
    end

    -- Escape single quotes in JSON for shell command
    json_data = json_data:gsub("'", "'\\''")

    local command = "curl -X POST '" .. webhook_url .. "' " ..
                   "--header 'Content-Type: application/json' " ..
                   "--data '" .. json_data .. "' " ..
                   "--connect-timeout 2 " ..
                   "--max-time 5 " ..
                   "> /dev/null 2>&1 &"

    -- Always log webhook POSTs (even if event logging disabled)
    freeswitch.consoleLog("info", "Webhook POST: " .. event_type .. " to " .. webhook_url)
    os.execute(command)
end

-- Helper function to map SIP response codes to human-readable status
function get_call_status(sip_code, hangup_cause)
	if sip_code == "403" then
		return "forbidden"
	elseif sip_code == "486" then
		return "busy"
	elseif sip_code == "603" then
		return "declined"
	elseif sip_code == "404" then
		return "not_found"
	elseif sip_code == "480" then
		return "unavailable"
	elseif sip_code == "487" then
		return "cancelled"
	elseif sip_code == "200" then
		return "answered"
	else
		return "rejected"
	end
end

-- Hangup handler - guaranteed to fire on ANY hangup
function hangup_handler(s, status)
    freeswitch.consoleLog("info", "Hangup handler triggered")

    local hangup_cause = session:getVariable("hangup_cause") or "UNKNOWN"
    local duration = session:getVariable("duration") or "0"
    local billsec = session:getVariable("billsec") or "0"
    local sip_hangup_disposition = session:getVariable("sip_hangup_disposition") or ""
    local appid = session:getVariable("appid") or ""

    -- Capture SIP response code and phrase
    local sip_term_status = session:getVariable("sip_term_status") or ""
    local sip_term_phrase = session:getVariable("sip_term_phrase") or ""
    local call_status = get_call_status(sip_term_status, hangup_cause)

    freeswitch.consoleLog("info", "SIP response: " .. sip_term_status .. " " .. sip_term_phrase .. " (status: " .. call_status .. ")")

    -- SIP outbound calls don't use Agora, so uid/channel/to/from are empty
    post_webhook("call_hangup", {
        uid = "",
        channel = "",
        to = "",
        from = "",
        direction = "outbound_sip",
        hangup_cause = hangup_cause,
        duration = duration,
        billsec = billsec,
        sip_disposition = sip_hangup_disposition,
        sip_response_code = sip_term_status,
        sip_response_phrase = sip_term_phrase,
        call_status = call_status,
        appid = appid
    })
end

function sleep(seconds)
    local cmd = string.format("sleep %s", seconds)
    os.execute(cmd)
end

local wav = session:getVariable("wav")
local loop = session:getVariable("loop");
local timeout = session:getVariable("timeout");
local appid = session:getVariable("appid") or "";

freeswitch.consoleLog("info", "wav " ..wav)
freeswitch.consoleLog("info", "loop " ..loop)
freeswitch.consoleLog("info", "timeout " ..timeout)

-- Post call_answered event (SIP outbound - no Agora)
post_webhook("call_answered", {
    uid = "",
    channel = "",
    to = "",
    from = "",
    direction = "outbound_sip",
    wav_file = wav,
    appid = appid
})

-- Register hangup handler (no arguments - uses hardcoded values for SIP outbound)
session:setHangupHook("hangup_handler")

local timeout_number = tonumber(timeout)

freeswitch.consoleLog("info", "timeout number " ..timeout_number)

local start_time = os.time();

while 1 do

	session:streamFile(wav)

	-- Check if the session is still active
	if session:ready() then
		-- Session is still active
		-- Your code here
		freeswitch.consoleLog("info", "Session is still there ------------------")
	else
		-- Session has been hung up
		-- Your code here to handle the hangup
		freeswitch.consoleLog("info", "Session hangup ------------------")
		break
	end

	sleep(1)

	freeswitch.consoleLog("info", " loop " ..loop)

	if loop == "false" then

		freeswitch.consoleLog("info", "loop breaking" ..loop)

		break
	end

	if timeout_number > 0 then
		local now = os.time()

		freeswitch.consoleLog("info", "diff " .. (now - start_time) .. " timeout_number " ..timeout_number)

		if now - start_time > timeout_number then 
			break
		end

	end

	

end
