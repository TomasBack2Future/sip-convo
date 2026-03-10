
package.path = package.path .. ";/usr/local/freeswitch/scripts/?.lua"
local config = require "config"


function replaceString(input, find, replace)
    return input:gsub(find, replace)
end

-- URL decode function
function url_decode(str)
    if not str then return "" end
    str = str:gsub('+', ' ')
    str = str:gsub('%%(%x%x)', function(h) return string.char(tonumber(h, 16)) end)
    return str
end

function execute_command(command)
    local handle = io.popen(command)
    local result = handle:read("*a")
    handle:close()
    return result
end

-- Load json library
local json = require "json"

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
    -- Try multiple variable names for duration
    local duration = session:getVariable("flow_billsec") or session:getVariable("billsec") or session:getVariable("duration") or "0"
    local billsec = session:getVariable("billsec") or "0"
    local sip_hangup_disposition = session:getVariable("sip_hangup_disposition") or ""

    -- Capture SIP response code and phrase
    local sip_term_status = session:getVariable("sip_term_status") or ""
    local sip_term_phrase = session:getVariable("sip_term_phrase") or ""
    local call_status = get_call_status(sip_term_status, hangup_cause)

    -- Get values from session variables instead of arguments
    local agora_uid = session:getVariable("agora_uid") or ""
    local agora_channelId = session:getVariable("agora_channelId") or ""
    local destination_number = session:getVariable("destination_number") or ""
    local origination_caller_id = session:getVariable("origination_caller_id_number") or ""
    local appid = session:getVariable("appid") or ""

    freeswitch.consoleLog("info", "Duration vars: flow_billsec=" .. (session:getVariable("flow_billsec") or "nil") ..
                                   " billsec=" .. billsec ..
                                   " duration=" .. (session:getVariable("duration") or "nil"))

    freeswitch.consoleLog("info", "SIP response: " .. sip_term_status .. " " .. sip_term_phrase .. " (status: " .. call_status .. ")")

    post_webhook("call_hangup", {
        uid = agora_uid,
        channel = agora_channelId,
        to = destination_number,
        from = origination_caller_id,
        direction = "outbound",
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

-- Modified before_call to post webhook
function before_call_with_webhook(agora_token, agora_uid, agora_channelId, from, to, appid, sdk_options)
    before_call(agora_token, agora_uid, agora_channelId)

    post_webhook("agora_bridge_start", {
        uid = agora_uid,
        channel = agora_channelId,
        to = to,
        from = from,
        direction = "outbound",
        appid = appid or "",
        sdk_options = sdk_options or ""
    })
end

function before_call(agora_token, agora_uid, agora_channelId)

	local callid = session:get_uuid()
	local command = "curl --connect-timeout 2 --max-time 5 --location '".. config.url .."' --header 'Authorization: Basic ".. config.token .."' --header 'Content-Type: application/json' --data '{\"action\" : \"start\",\"token\": \"" .. agora_token .. "\",\"uid\": \"" .. agora_uid .."\", \"channel\": \"" .. agora_channelId .."\", \"callid\": \"" .. callid .."\"}'"
        freeswitch.consoleLog("info", "before_call Command  " ..command);
        local result = execute_command(command)
        freeswitch.consoleLog("info", "before_call result " ..result);

end

function after_call(agora_token, agora_uid, agora_channelId, from, to, appid)

	local callid = session:get_uuid()
	local command = "curl --connect-timeout 2 --max-time 5 --location '".. config.url .."' --header 'Authorization: Basic ".. config.token .."' --header 'Content-Type: application/json' --data '{\"action\" : \"end\",\"token\": \"" .. agora_token .. "\",\"uid\": \"" .. agora_uid .."\", \"channel\": \"" .. agora_channelId .."\", \"callid\": \"" .. callid .."\"}'"
        freeswitch.consoleLog("info", "after_call Command  " ..command);
        local result = execute_command(command)
        freeswitch.consoleLog("info", "after_call result " ..result);

	post_webhook("agora_bridge_end", {
		uid = agora_uid,
		channel = agora_channelId,
		to = to,
		from = from,
		direction = "outbound",
		appid = appid or ""
	})

end


function file_exists(filename)
    local cmd = string.format("ls %s", filename)  -- For Unix-based systems
    -- local cmd = string.format("dir /B %s", filename)  -- For Windows

    local file = io.popen(cmd)
    local output = file:read("*a")
    file:close()

    return output ~= ""

end

function fetch_greeting(filename, caller_number) 

	local full_filename = "".. config.fs_sounds_path .."/outbound/" .. caller_number .. "/" .. filename
	if file_exists(full_filename) then
		return full_filename
	end

	freeswitch.consoleLog("info", "file not exist in number path " ..full_filename);

	return "".. config.fs_sounds_path .."/outbound/default/" .. filename
end

local caller_number = session:getVariable("destination_number")
local number = replaceString(caller_number, "+", "")
local from = session:getVariable("origination_caller_id_number") 
from = replaceString(from, "+", "")

freeswitch.consoleLog("info", "destination number " ..caller_number)
freeswitch.consoleLog("info", "destination number without + " ..number)
freeswitch.consoleLog("info", "from number  " ..from)


local dtmf = session:getVariable("dtmf")
if dtmf ~= nil then
	
	if dtmf ~= "" then 

		freeswitch.consoleLog("info", "dtmf " ..dtmf)
		session:sleep(1000)
		session:execute("send_dtmf", dtmf)

	end

end

local agora_token = session:getVariable("agora_token")
local agora_channelId = session:getVariable("agora_channelId");
local agora_uid = session:getVariable("agora_uid");
local agora_prompt = session:getVariable("agora_prompt");
local appid = session:getVariable("appid") or "";
local sdk_options = session:getVariable("sdk_options") or "";
local audio_scenario = session:getVariable("audio_scenario") or "";

-- Read bridge connection variables for external bridge mode
-- Use "NONE" as placeholder when not set to preserve argument positions
-- (switch_separate_string skips consecutive spaces, so empty strings would break positional alignment)
local bridge_ip_raw = session:getVariable("agora_bridge_ip") or ""
local bridge_port_raw = session:getVariable("agora_bridge_port") or ""
local bridge_ip = bridge_ip_raw ~= "" and bridge_ip_raw or "NONE"
local bridge_port = bridge_port_raw ~= "" and bridge_port_raw or "NONE"

if bridge_ip_raw ~= "" and bridge_port_raw ~= "" then
	freeswitch.consoleLog("info", "External bridge mode: ip=" .. bridge_ip_raw .. " port=" .. bridge_port_raw)
else
	freeswitch.consoleLog("info", "Legacy bridge mode (no agora_bridge_ip/agora_bridge_port set)")
end

-- Keep sdk_options URL-encoded to safely pass to mod_agora (will decode there)
-- This prevents spaces in JSON from breaking argument parsing
if sdk_options ~= "" then
	freeswitch.consoleLog("info", "SDK Options (URL-encoded): " .. sdk_options);
end

if audio_scenario ~= "" then
	freeswitch.consoleLog("info", "Audio Scenario: " .. audio_scenario);
end

-- Post call_answered event (call is already connected at this point)
post_webhook("call_answered", {
	uid = agora_uid,
	channel = agora_channelId,
	to = caller_number,
	from = session:getVariable("origination_caller_id_number") or from,
	direction = "outbound",
	appid = appid
})

-- Register hangup handler (no arguments - uses session variables)
session:setHangupHook("hangup_handler")

freeswitch.consoleLog("info", "agora_token " ..agora_token)
freeswitch.consoleLog("info", "agora_channelId " ..agora_channelId)
freeswitch.consoleLog("info", "agora_uid " ..agora_uid)

if agora_prompt then
	freeswitch.consoleLog("info", "agora_prompt " ..agora_prompt);
	if agora_prompt == "false" then
		-- No beep - connect directly
		before_call_with_webhook(agora_token, agora_uid, agora_channelId, session:getVariable("origination_caller_id_number") or from, caller_number, appid, sdk_options)
		-- Always pass both sdk_options and audio_scenario (use "NONE" placeholder for empty to maintain arg positions)
		local sdk_arg = sdk_options ~= "" and sdk_options or "NONE"
		local audio_arg = audio_scenario ~= "" and audio_scenario or "NONE"
		session:execute("agora", bridge_ip .. " " .. bridge_port .. " " .. agora_token .. " " .. agora_uid .. " " .. agora_channelId .. " " .. sdk_arg .. " " .. audio_arg)
		after_call(agora_token, agora_uid, agora_channelId, session:getVariable("origination_caller_id_number") or from, caller_number, appid)
		return
	elseif agora_prompt == "beep" then
		-- Play beep then connect (old "false" behavior)
		session:streamFile(fetch_greeting("beep.wav", from));
		before_call_with_webhook(agora_token, agora_uid, agora_channelId, session:getVariable("origination_caller_id_number") or from, caller_number, appid, sdk_options)
		-- Always pass both sdk_options and audio_scenario (use "NONE" placeholder for empty to maintain arg positions)
		local sdk_arg = sdk_options ~= "" and sdk_options or "NONE"
		local audio_arg = audio_scenario ~= "" and audio_scenario or "NONE"
		session:execute("agora", bridge_ip .. " " .. bridge_port .. " " .. agora_token .. " " .. agora_uid .. " " .. agora_channelId .. " " .. sdk_arg .. " " .. audio_arg)
		after_call(agora_token, agora_uid, agora_channelId, session:getVariable("origination_caller_id_number") or from, caller_number, appid)
		return
	end
end


-- Prompt the caller to enter digits
local digits = session:playAndGetDigits(1, 1, 1, 10000, "#", fetch_greeting("fs-prompt-outbound.wav", from), "", "")
local is_pin_success = false

if digits then

        freeswitch.consoleLog("info", "Digits entered: " .. digits)

	if agora_prompt then
		freeswitch.consoleLog("info", "agora_prompt " ..agora_prompt);
		local len = string.len(digits)
		freeswitch.consoleLog("info", "len " ..len);
		if len > 0 then
			if agora_prompt == "lazy" then
				session:streamFile(fetch_greeting("beep.wav", from));
				before_call_with_webhook(agora_token, agora_uid, agora_channelId, session:getVariable("origination_caller_id_number") or from, caller_number, appid, sdk_options)
				-- Always pass both sdk_options and audio_scenario (use "NONE" placeholder for empty to maintain arg positions)
				local sdk_arg = sdk_options ~= "" and sdk_options or "NONE"
				local audio_arg = audio_scenario ~= "" and audio_scenario or "NONE"
				session:execute("agora", bridge_ip .. " " .. bridge_port .. " " .. agora_token .. " " .. agora_uid .. " " .. agora_channelId .. " " .. sdk_arg .. " " .. audio_arg)
				after_call(agora_token, agora_uid, agora_channelId, session:getVariable("origination_caller_id_number") or from, caller_number, appid)
				return
			end
		end
	end



	if digits == "1"  then

		freeswitch.consoleLog("info", "Pressed 1 going to agora");
		session:streamFile(fetch_greeting("beep.wav", from));
		before_call_with_webhook(agora_token, agora_uid, agora_channelId, session:getVariable("origination_caller_id_number") or from, caller_number, appid, sdk_options)
		-- Always pass both sdk_options and audio_scenario (use "NONE" placeholder for empty to maintain arg positions)
		local sdk_arg = sdk_options ~= "" and sdk_options or "NONE"
		local audio_arg = audio_scenario ~= "" and audio_scenario or "NONE"
		session:execute("agora", bridge_ip .. " " .. bridge_port .. " " .. agora_token .. " " .. agora_uid .. " " .. agora_channelId .. " " .. sdk_arg .. " " .. audio_arg)
		after_call(agora_token, agora_uid, agora_channelId, session:getVariable("origination_caller_id_number") or from, caller_number, appid)

	else 
		session:streamFile(fetch_greeting("fs-pstn-outbound-goodbye.wav", from))
	end

else
	session:streamFile(fetch_greeting("fs-pstn-outbound-goodbye.wav", from))
end
