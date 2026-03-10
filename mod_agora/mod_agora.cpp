/*
 * FreeSWITCH Modular Media Switching Software Library / Soft-Switch Application
 * Copyright (C) 2005-2021, Anthony Minessale II <anthm@freeswitch.org>
 *
 * Version: MPL 1.1
 *
 * The contents of this file are subject to the Mozilla Public License Version
 * 1.1 (the "License"); you may not use this file except in compliance with
 * the License. You may obtain a copy of the License at
 * http://www.mozilla.org/MPL/
 *
 * Software distributed under the License is distributed on an "AS IS" basis,
 * WITHOUT WARRANTY OF ANY KIND, either express or implied. See the License
 * for the specific language governing rights and limitations under the
 * License.
 *
 * The Original Code is FreeSWITCH Modular Media Switching Software Library / Soft-Switch Application
 *
 * The Initial Developer of the Original Code is
 * Anthony Minessale II <anthm@freeswitch.org>
 * Portions created by the Initial Developer are Copyright (C)
 * the Initial Developer. All Rights Reserved.
 *
 * Contributor(s):
 * Chris Rienzo <chris@signalwire.com>
 * Seven Du <dujinfang@gmail.com>
 *
 *
 * mog_agora.c -- mock module interfaces for testing
 *
 */

#include <switch.h>

#define MAX_BUFFER 1024
#define AGORA_COMMAND "/usr/local/freeswitch/bin/freeswitch_agora_audio"
#define AGORA_ADDRESS "127.0.0.1"
#define DEFAULT_CALL_TIMEOUT 3600

struct AgoraFSObject {
	int fs_port;
	int sockfd;
	int is_running;
	int is_stopped;
	void *session;	   // This is FS Session
	void *write_frame; // This is write frame
	void *sender;
	int (*receive_frame)(void *, void *, size_t);
	int (*outbound_connected)(void *, void *);
};

struct ArgsAgoraFSObject {
	char *token;
	char *uid;
	char *channelId;
	char *ringing;
	struct AgoraFSObject *incoming_agora_fs_object;
};

struct PortUsageObject {
	int fs_port;
	int agora_port;
	int use;
	int is_previously_used;
};

int port_count = 60000;
char *agora_command = NULL;
char *agora_ip_address = NULL;
struct PortUsageObject port_usage[60000];
switch_mutex_t *port_mutex;

SWITCH_MODULE_LOAD_FUNCTION(mod_agora_load);
SWITCH_MODULE_SHUTDOWN_FUNCTION(mod_agora_shutdown);
SWITCH_MODULE_DEFINITION(mod_agora, mod_agora_load, mod_agora_shutdown, NULL);

const char *mod_agora_cf_name = "agora.conf";

long long now()
{

	struct timespec now;
	clock_gettime(CLOCK_REALTIME, &now);
	return now.tv_sec * 1000LL + now.tv_nsec / 1000000LL;
}

int is_port_bindable(int port)
{
	int sockfd;
	struct sockaddr_in addr;

	if ((sockfd = socket(AF_INET, SOCK_DGRAM, 0)) == -1) {
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Unable to create socket\n");
		perror("socket");
		return -1;
	}

	// Enable SO_REUSEADDR to avoid TIME_WAIT port binding issues
	int reuse = 1;
	if (setsockopt(sockfd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse)) < 0) {
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "setsockopt SO_REUSEADDR failed\n");
		close(sockfd);
		return -1;
	}

	memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = inet_addr(agora_ip_address);
    addr.sin_port = htons(port); // Port number you want to check

    // Try to bind to the port
    if (bind(sockfd, (struct sockaddr*)&addr, sizeof(addr)) == -1) {
        if (errno == EADDRINUSE) {
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "Port is not bindable, it's already in use. port %d\n", port);
        } else {
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "Port is bindable error port %d\n", port);
        }
		return -1;
    } else {
        switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Port  %d is bindable\n", port);
        close(sockfd);
    }

	port = port + 1; // Trying agora port

	if ((sockfd = socket(AF_INET, SOCK_DGRAM, 0)) == -1) {
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Unable to create socket 2\n");
		perror("socket");
		return -1;
	}

	// Enable SO_REUSEADDR to avoid TIME_WAIT port binding issues
	if (setsockopt(sockfd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse)) < 0) {
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "setsockopt SO_REUSEADDR failed for agora port\n");
		close(sockfd);
		return -1;
	}

	memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = inet_addr(agora_ip_address);
    addr.sin_port = htons(port); // Port number you want to check

    // Try to bind to the port
    if (bind(sockfd, (struct sockaddr*)&addr, sizeof(addr)) == -1) {
        if (errno == EADDRINUSE) {
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "Port is not bindable, it's already in use. port %d address %s\n", port, agora_ip_address);
        } else {
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "Port is bindable error port %d address %s \n", port, agora_ip_address);
        }
		return -1;
    } else {
        switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Port  %d is bindable agora_ip_address %s\n", port, agora_ip_address);
        close(sockfd);
    }

	return 0;

}


void free_udp_port(int fs_port)
{

	int i = 0;

	switch_mutex_lock(port_mutex);
	for (i = 0; i < port_count; i++) {
		if (port_usage[i].fs_port == fs_port) {
			port_usage[i].use = 0;
			break;
		}
	}
	switch_mutex_unlock(port_mutex);
}

int fetch_udp_port()
{
	int i = 0;

	switch_mutex_lock(port_mutex);
	for (i = 0; i < port_count; i++) {
		if (port_usage[i].use == 0 && port_usage[i].is_previously_used == 0 && is_port_bindable(port_usage[i].fs_port) == 0) {
			port_usage[i].use = 1;
			port_usage[i].is_previously_used = 1;
			switch_mutex_unlock(port_mutex);
			return port_usage[i].fs_port;
		}
	}

	// Round robin is Done now make sure all unused ports

	for (i = 0; i < port_count; i++) {
		if (port_usage[i].use == 0) { port_usage[i].is_previously_used = 0; }
	}

	// Refesh again
	for (i = 0; i < port_count; i++) {
		if (port_usage[i].use == 0 && port_usage[i].is_previously_used == 0 && is_port_bindable(port_usage[i].fs_port) == 0) {
			port_usage[i].use = 1;
			port_usage[i].is_previously_used = 1;
			switch_mutex_unlock(port_mutex);
			return port_usage[i].fs_port;
		}
	}

	switch_mutex_unlock(port_mutex);

	return -1;
}


int receive_incoming_frame_from_agora(void *obj, void *buffer, size_t writeBytes)
{

	struct AgoraFSObject *incoming_agora_fs_object = (struct AgoraFSObject *)obj;
	switch_core_session_t *session = (switch_core_session_t *)incoming_agora_fs_object->session;
	uint8_t buf[512];
	pthread_t tid = pthread_self(); // Get the thread ID
	long long current_time = now();

	if (incoming_agora_fs_object->is_running == 0) { return -1; }

	if (incoming_agora_fs_object->write_frame == NULL) {
		fprintf(stderr, "write_frame object is NULL\n");
		return -1;
	}

	switch_frame_t *write_frame = (switch_frame_t *)incoming_agora_fs_object->write_frame;
	memcpy(buf, (uint8_t *)buffer, writeBytes + 1);

	write_frame->data = (uint8_t *)&buf;
	write_frame->datalen = writeBytes;
	write_frame->samples = write_frame->datalen / 2;

	//	switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "before [%lu][%lld] uid %s\n", (unsigned long)tid,
	//current_time, switch_core_session_get_uuid(session));

	if (switch_core_session_write_frame(session, write_frame, SWITCH_IO_FLAG_NONE, 0) != SWITCH_STATUS_SUCCESS) {
		return -1;
	}

	long long diff = (now() - current_time);

	//	if(diff > 25) {
	switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO,
					  "[%lu][%lld]xxxx Received incoming frame length %d session %p, write_frame %p uid %s\n",
					  (unsigned long)tid, diff, (int)writeBytes, (void *)session, (void *)write_frame,
					  switch_core_session_get_uuid(session));
	// Here will send it to the FS. We will convert and send the details to the Fs
	//	}
	return 0;
}

void *SWITCH_THREAD_FUNC agora_thread_function(switch_thread_t *thread, void *data)
{

	struct ArgsAgoraFSObject *object = (struct ArgsAgoraFSObject *)data;
	struct AgoraFSObject *incoming_agora_fs_object = object->incoming_agora_fs_object;
	switch_core_session_t *session = (switch_core_session_t *)incoming_agora_fs_object->session;
	struct sockaddr_in cliaddr;
	socklen_t len = sizeof(cliaddr);
	uint8_t payload_data[MAX_BUFFER];
	uint8_t buf[512];
	int ret;
	int log=1;

	if (!session) {
        	switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "Invalid session pointer\n");
        	return NULL;
    	}

	switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO,
					  "Audio Receiver Agora Thread started started fd %d, token %s, channelId %s uid %s\n",
					  incoming_agora_fs_object->sockfd, object->token, object->channelId, object->uid);

	while (incoming_agora_fs_object->is_running == 1) {

		ret = recvfrom(incoming_agora_fs_object->sockfd, (uint8_t *)payload_data, MAX_BUFFER, MSG_WAITALL,
					   (struct sockaddr *)&cliaddr, &len);
		if (ret == -1 && errno != EWOULDBLOCK) {
      			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "recvfrom() failed, %s, errno = %d, sockfd = %d, buffer size = %d, len = %d, flags = %d\n", strerror(errno), errno, incoming_agora_fs_object->sockfd, MAX_BUFFER, len, MSG_WAITALL);
			perror("recvfrom error");
			break;
		} else if (ret == -1) {
			usleep(10000); // Just waiting 10 milling second if no data receiver as we are doing on nonblock mode
			continue;
		}
		else if (ret == 0) {
            		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Connection closed by peer\n");
            		//break;
        	}

		switch_frame_t *write_frame = (switch_frame_t *)incoming_agora_fs_object->write_frame;
		
		// Point directly to received PCM data (no unnecessary copy)
		write_frame->data = (uint8_t *)payload_data;
		write_frame->datalen = ret;
		write_frame->samples = write_frame->datalen / 2;
		// Agora sends 16kHz PCM (320 bytes = 160 samples @ 10ms intervals)
		// FreeSWITCH will handle resampling/transcoding to the negotiated codec

        	if (!write_frame || !write_frame->codec) {
            		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR,
                              "Invalid write_frame or codec before switch_core_session_write_frame");
            		continue;  // Skip this frame if invalid
        	}

		switch_status_t status = switch_core_session_write_frame(session, write_frame, SWITCH_IO_FLAG_NONE, 0);
                if (status != SWITCH_STATUS_SUCCESS) {
                        switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "1Not able to send, status: %d\n", status);
                        break;
                }
	}

	switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "1Receiver Thread finished\n");
	incoming_agora_fs_object->is_stopped = 1;
	return NULL;
}

void update_end_event_to_agora(struct AgoraFSObject *incoming_agora_fs_object, int sockfd, struct sockaddr_in *target_addr) {

	int i = 0;

	for(i = 0; i < 5; i ++) {
		// Sending 5 times make sure if there is a udp packet loss 
		const char *end_buf = "END";
		sendto(sockfd, (const uint8_t *)end_buf, 3, 0, (const struct sockaddr *)target_addr, sizeof(*target_addr));
	}

}

SWITCH_DECLARE(switch_status_t)
switch_read_audio_for_agora(struct AgoraFSObject *incoming_agora_fs_object, switch_core_session_t *session, int sockfd, struct sockaddr_in *target_addr)
{
	switch_channel_t *channel = switch_core_session_get_channel(session);
	switch_frame_t *read_frame;
	switch_codec_t codec, write_codec = {0};
	char *codec_name;
	switch_status_t status = SWITCH_STATUS_SUCCESS;
	const char *p;
	const char *vval;
	time_t start = 0;
	uint32_t org_silence_hits = 0;
	int asis = 0;
	int32_t sample_start = 0;
	int waste_resources = 1400, fill_cng = 0;
	switch_codec_implementation_t read_impl = {(switch_codec_type_t)0};
	switch_frame_t write_frame = {0};
	unsigned char write_buf[SWITCH_RECOMMENDED_BUFFER_SIZE] = {0};
	switch_event_t *event;
	int divisor = 0;
	int file_flags = SWITCH_FILE_FLAG_WRITE | SWITCH_FILE_DATA_SHORT;
	int restart_limit_on_dtmf = 0;
	const char *prefix, *var, *video_file = NULL;
	int vid_play_file_flags = SWITCH_FILE_FLAG_READ | SWITCH_FILE_DATA_SHORT | SWITCH_FILE_FLAG_VIDEO;
	int echo_on = 0;
	const char *file_trimmed_ms = NULL;
	const char *file_size = NULL;
	const char *file_trimmed = NULL;
	pthread_t tid = pthread_self();
	int call_timeout = DEFAULT_CALL_TIMEOUT; 
	long long current_time = now();

	const char *timeout_str = switch_channel_get_variable(channel, "TIMEOUT");
	if(timeout_str != NULL) {
		call_timeout = atoi(timeout_str);
		if(call_timeout == 0) {
			call_timeout = DEFAULT_CALL_TIMEOUT;
		}
	}

	if (switch_channel_pre_answer(channel) != SWITCH_STATUS_SUCCESS) { return SWITCH_STATUS_FALSE; }

	prefix = SWITCH_GLOBAL_dirs.sounds_dir;

	if (!switch_channel_media_ready(channel)) { return SWITCH_STATUS_FALSE; }

	switch_core_session_get_read_impl(session, &read_impl);

	if (!(divisor = read_impl.actual_samples_per_second / 8000)) { divisor = 1; }

	if (asis && read_impl.encoded_bytes_per_packet == 0) {
		switch_log_printf(SWITCH_CHANNEL_SESSION_LOG(session), SWITCH_LOG_ERROR,
						  "%s cannot play or record native files with variable length data\n",
						  switch_channel_get_name(channel));
		switch_core_session_reset(session, SWITCH_TRUE, SWITCH_TRUE);
		return SWITCH_STATUS_GENERR;
	}

	if (fill_cng || waste_resources) {

		if (switch_core_codec_init(&write_codec, "L16", NULL, NULL, 16000, 10, 1,
								   SWITCH_CODEC_FLAG_ENCODE | SWITCH_CODEC_FLAG_DECODE,
								   NULL, switch_core_session_get_pool(session)) == SWITCH_STATUS_SUCCESS) {
			switch_log_printf(SWITCH_CHANNEL_SESSION_LOG(session), SWITCH_LOG_INFO,
							  "Raw Codec Activated for Agora audio (16kHz PCM)\n");
			write_frame.data = write_buf;
			write_frame.buflen = sizeof(write_buf);
			write_frame.datalen = 160 * 2; // 16kHz @ 10ms = 160 samples * 2 bytes = 320 bytes
			write_frame.samples = 160;     // 16kHz @ 10ms = 160 samples
			write_frame.codec = &write_codec;
		} else {
			return SWITCH_STATUS_FALSE;
		}
	}

	switch_channel_set_variable(channel, "silence_hits_exhausted", "false");

	if (!asis) {
		switch_codec_settings_t codec_settings = {{0}};

		if (switch_core_codec_init(&codec, "OPUS", "mod_opus", NULL, 16000, 20, 1,
								   SWITCH_CODEC_FLAG_ENCODE | SWITCH_CODEC_FLAG_DECODE, &codec_settings,
								   switch_core_session_get_pool(session)) == SWITCH_STATUS_SUCCESS) {

			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Raw Codec Activated for reading\n");
			switch_core_session_set_read_codec(session, &codec);

		} else {
			return SWITCH_STATUS_FALSE;
		}
	}

	incoming_agora_fs_object->write_frame = &write_frame;

	for (;;) {

		switch_size_t len;

		if (!switch_channel_ready(channel)) {
			status = SWITCH_STATUS_FALSE;
			break;
		}

		if (switch_channel_test_flag(channel, CF_BREAK)) {
			switch_channel_clear_flag(channel, CF_BREAK);
			status = SWITCH_STATUS_BREAK;
			break;
		}

		switch_ivr_parse_all_events(session);

		status = switch_core_session_read_frame(session, &read_frame, SWITCH_IO_FLAG_NONE, 0);
		if (!SWITCH_READ_ACCEPTABLE(status)) { break; }

		/*
			if (!switch_test_flag(read_frame, SFF_CNG) && incoming_agora_fs_object->sender != NULL) {
					//fprintf(stderr, "Reading Audio Sending to %d session %s\n", read_frame->datalen,
		   switch_core_session_get_uuid(session)); send_opuc_audio(incoming_agora_fs_object->sender, (const uint8_t
		   *)read_frame->data, read_frame->datalen, 1, read_frame->rate, read_frame->samples, read_frame->channels, 1,
		   1, 0);
			}
			*/

		if (!switch_test_flag(read_frame, SFF_CNG)) {
			//    fprintf(stderr, "Reading Audio Sending to %d session %s\n", read_frame->datalen,
			//    switch_core_session_get_uuid(session));
			sendto(sockfd, (const uint8_t *)read_frame->data, read_frame->datalen, 0,
				   (const struct sockaddr *)target_addr, sizeof(*target_addr));
		}

		if(now() - current_time > (call_timeout * 1000)) {
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Call Timeout here timeout %d now %lld, current_time %lld, diff %lld \n", call_timeout, now(), current_time, (now() - current_time));
			break;
		}


	}

	incoming_agora_fs_object->is_running = 0;

	while(incoming_agora_fs_object->is_stopped == 0) {
		usleep(100000);
	}


	if (fill_cng || waste_resources) { switch_core_codec_destroy(&write_codec); }

	if (!asis) { switch_core_codec_destroy(&codec); }

	switch_core_session_reset(session, SWITCH_TRUE, SWITCH_TRUE);

	return status;
}

SWITCH_STANDARD_APP(agora_function)
{

	int i = 0;
	switch_threadattr_t *thd_attr = NULL;
	switch_thread_t *thread = NULL;
	struct AgoraFSObject incoming_agora_fs_object;
	switch_memory_pool_t *pool;
	char *mydata, *argv[7] = {0};  // 7 args: bridge_ip, bridge_port, token, uid, channelId, sdk_options, audio_scenario
	struct ArgsAgoraFSObject argsObject;

	// Variables for codec detection
	const char* codec_name = "UNKNOWN";
	uint32_t sample_rate = 16000; // Default fallback
	const char* sdk_options = "";  // SDK options (optional)
	const char* audio_scenario = "";  // Audio scenario (optional)
	int sockfd;
	struct sockaddr_in servaddr;
	char command[1024];
	int ret;

	if (!zstr(data) && (mydata = switch_core_session_strdup(session, data))) {
		switch_separate_string(mydata, ' ', argv, (sizeof(argv) / sizeof(argv[0])));
	} else {
		switch_log_printf(SWITCH_CHANNEL_SESSION_LOG(session), SWITCH_LOG_ERROR, "No file specified.\n");
		return;
	}

	/* ===== External Bridge Mode Detection (Requirements 1.1-1.4, 5.1-5.3) ===== */
	switch_channel_t *channel = switch_core_session_get_channel(session);
	const char *bridge_ip_var = switch_channel_get_variable(channel, "agora_bridge_ip");
	const char *bridge_port_var = switch_channel_get_variable(channel, "agora_bridge_port");
	int external_bridge_mode = 0;

	int has_bridge_ip = (bridge_ip_var && strlen(bridge_ip_var) > 0);
	int has_bridge_port = (bridge_port_var && strlen(bridge_port_var) > 0);

	if (has_bridge_ip && has_bridge_port) {
		/* Both variables are set and non-empty — validate before activating external mode */

		/* Validate IP address with inet_addr() (Requirement 5.1) */
		if (inet_addr(bridge_ip_var) == INADDR_NONE) {
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR,
				"agora_bridge_ip '%s' is not a valid IPv4 address, falling back to legacy mode\n", bridge_ip_var);
			external_bridge_mode = 0;
		} else {
			/* Validate port with atoi() (Requirements 5.2, 5.3) */
			int bridge_port_val = atoi(bridge_port_var);
			if (bridge_port_val <= 0) {
				switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR,
					"agora_bridge_port '%s' is invalid (parsed as %d), falling back to legacy mode\n",
					bridge_port_var, bridge_port_val);
				external_bridge_mode = 0;
			} else {
				/* Both valid — activate external bridge mode (Requirement 1.1) */
				external_bridge_mode = 1;
				switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO,
					"External bridge mode activated: ip=%s port=%d\n", bridge_ip_var, bridge_port_val);
			}
		}
	} else if (has_bridge_ip || has_bridge_port) {
		/* Only one variable is set — warn and fall back to legacy mode (Requirement 1.3) */
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_WARNING,
			"Only one of agora_bridge_ip/agora_bridge_port is set (ip=%s, port=%s), "
			"both are required for external bridge mode. Falling back to legacy mode.\n",
			has_bridge_ip ? bridge_ip_var : "(not set)",
			has_bridge_port ? bridge_port_var : "(not set)");
		external_bridge_mode = 0;
	}
	/* else: neither set or both empty — legacy mode (Requirements 1.2, 1.4) */

	/* ===== End External Bridge Mode Detection ===== */

	// Extract sdk_options if provided (6th argument, index 5: bridge_ip bridge_port token uid channel sdk_options audio_scenario)
	// sdk_options arrives URL-encoded to safely handle spaces/special chars in JSON
	// "NONE" is used as placeholder for empty values to maintain argument positions
	if (argv[5] && strlen(argv[5]) > 0 && strcmp(argv[5], "NONE") != 0) {
		char *decoded = switch_core_session_strdup(session, argv[5]);
		switch_url_decode(decoded);  // Decode URL-encoded JSON in-place
		sdk_options = decoded;
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "SDK Options (decoded): %s\n", sdk_options);
	}

	// Extract audio_scenario if provided (7th argument, index 6)
	// "NONE" is used as placeholder for empty values to maintain argument positions
	if (argv[6] && strlen(argv[6]) > 0 && strcmp(argv[6], "NONE") != 0) {
		audio_scenario = argv[6];
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Audio Scenario: %s\n", audio_scenario);
	}

	switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Connecting to Agora.io token %s, uid %s, channel %s\n",
					  argv[2], argv[3], argv[4]);

	argsObject.token = argv[2];
	argsObject.uid = argv[3];
	argsObject.channelId = argv[4];
	argsObject.ringing = NULL;  // No longer used (was argv[3])
	argsObject.incoming_agora_fs_object = &incoming_agora_fs_object;

	/* ===== Socket Setup and Bridge Spawning (Requirements 2.1-2.4, 3.1-3.4) ===== */
	int is_external_bridge = external_bridge_mode;
	struct sockaddr_in target_addr;

	incoming_agora_fs_object.is_running = 1;
	incoming_agora_fs_object.is_stopped = 0;
	incoming_agora_fs_object.session = session;
	incoming_agora_fs_object.write_frame = NULL;
	incoming_agora_fs_object.sender = NULL;
	incoming_agora_fs_object.receive_frame = receive_incoming_frame_from_agora;

	if (is_external_bridge) {
		/* ===== External Bridge Mode: bind to 0.0.0.0:0, skip fetch_udp_port() and system() ===== */
		int bridge_port_val = atoi(bridge_port_var);

		incoming_agora_fs_object.fs_port = -1; /* Sentinel: not using port pool */

		if ((sockfd = socket(AF_INET, SOCK_DGRAM, 0)) < 0) {
			perror("socket creation failed");
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_CRIT,
				"socket creation failed in external bridge mode\n");
			return;
		}

		/* Bind local UDP socket to 0.0.0.0:0 — OS assigns an available port (Requirement 2.1) */
		memset(&servaddr, 0, sizeof(servaddr));
		servaddr.sin_family = AF_INET;
		servaddr.sin_addr.s_addr = htonl(INADDR_ANY);
		servaddr.sin_port = htons(0);

		if (bind(sockfd, (const struct sockaddr *)&servaddr, sizeof(servaddr)) < 0) {
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR,
				"Bind failed in external bridge mode\n");
			close(sockfd);
			return;
		}

		/* Configure target address for sendto: bridge_ip:bridge_port (Requirement 2.2) */
		memset(&target_addr, 0, sizeof(target_addr));
		target_addr.sin_family = AF_INET;
		target_addr.sin_addr.s_addr = inet_addr(bridge_ip_var);
		target_addr.sin_port = htons(bridge_port_val);

		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO,
			"External bridge socket bound to 0.0.0.0:0, target %s:%d\n",
			bridge_ip_var, bridge_port_val);

		/* Skip fetch_udp_port() (Requirement 2.3) and system() spawn (Requirement 2.4) */

	} else {
		/* ===== Legacy Mode: fetch_udp_port, bind to allocated port, system() spawn ===== */
		incoming_agora_fs_object.fs_port = fetch_udp_port();

		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Got Freeswitch port %d\n", incoming_agora_fs_object.fs_port);

		if (incoming_agora_fs_object.fs_port == -1) { 
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_CRIT, "Not able to allocate port port_count %d\n", port_count);
			return; 
		}

		if ((sockfd = socket(AF_INET, SOCK_DGRAM, 0)) < 0) {
			perror("socket creation failed");
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_CRIT, "socket creation failed fs_port %d\n", incoming_agora_fs_object.fs_port );
			return;
		}

		memset(&servaddr, 0, sizeof(servaddr));
		servaddr.sin_family = AF_INET;
		servaddr.sin_addr.s_addr = inet_addr(agora_ip_address);
		servaddr.sin_port = htons(incoming_agora_fs_object.fs_port);

		if (bind(sockfd, (const struct sockaddr *)&servaddr, sizeof(servaddr)) < 0) {
			switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "Bind failed port %d\n", incoming_agora_fs_object.fs_port);
			free_udp_port(incoming_agora_fs_object.fs_port);
			return;
		}

		/* Configure legacy target address: agora_ip_address:fs_port+1 */
		memset(&target_addr, 0, sizeof(target_addr));
		target_addr.sin_family = AF_INET;
		target_addr.sin_addr.s_addr = inet_addr(agora_ip_address);
		target_addr.sin_port = htons(incoming_agora_fs_object.fs_port + 1);
	}

	// Set socket to non-blocking (both modes)
	int flags = fcntl(sockfd, F_GETFL, 0);
	if (flags == -1) {
		perror("fcntl F_GETFL error");
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "fcntl F_GETFL error\n");
		if (!is_external_bridge) free_udp_port(incoming_agora_fs_object.fs_port);
		return;
	}
	if (fcntl(sockfd, F_SETFL, flags | O_NONBLOCK) == -1) {
		perror("fcntl F_SETFL error");
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "fcntl F_SETFL error\n");
		if (!is_external_bridge) free_udp_port(incoming_agora_fs_object.fs_port);
		return;
	}

	incoming_agora_fs_object.sockfd = sockfd;

	pool = switch_core_session_get_pool(session);
	switch_threadattr_create(&thd_attr, pool);
	switch_threadattr_detach_set(thd_attr, 1);
	switch_threadattr_priority_set(thd_attr, SWITCH_PRI_REALTIME);
	switch_threadattr_stacksize_set(thd_attr, SWITCH_THREAD_STACKSIZE);

	switch_thread_create(&thread, thd_attr, agora_thread_function, (void *)&argsObject, pool);

	if (!is_external_bridge) {
		// Executing system command (legacy mode only)

		// Get negotiated codec info for dynamic sample rate BEFORE building command
		switch_codec_implementation_t read_impl = {(switch_codec_type_t)0};
		switch_core_session_get_read_impl(session, &read_impl);
		if (read_impl.iananame) {
			codec_name = read_impl.iananame;
			sample_rate = read_impl.actual_samples_per_second;
		}
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Detected negotiated codec: %s at %u Hz\n", codec_name, sample_rate);

		memset(command, 0x0, sizeof(command));
		if (strncmp(argsObject.channelId, "testc", 5) == 0) {
			// channelId begins with "testc"
			if (strlen(sdk_options) > 0 && strlen(audio_scenario) > 0) {
				snprintf(command, sizeof(command) - 1, "%s --token '%s' --channelId '%s' --userId '%s' --ip '%s' --port %d --ringing 1 --codec '%s' --sampleRate %u --audioScenario %s --sdkOptions '%s' 2> /dev/null &",
				agora_command, argsObject.token, argsObject.channelId, argsObject.uid, agora_ip_address,
				(incoming_agora_fs_object.fs_port + 1), codec_name, sample_rate, audio_scenario, sdk_options);
			} else if (strlen(sdk_options) > 0) {
				snprintf(command, sizeof(command) - 1, "%s --token '%s' --channelId '%s' --userId '%s' --ip '%s' --port %d --ringing 1 --codec '%s' --sampleRate %u --sdkOptions '%s' 2> /dev/null &",
				agora_command, argsObject.token, argsObject.channelId, argsObject.uid, agora_ip_address,
				(incoming_agora_fs_object.fs_port + 1), codec_name, sample_rate, sdk_options);
			} else if (strlen(audio_scenario) > 0) {
				snprintf(command, sizeof(command) - 1, "%s --token '%s' --channelId '%s' --userId '%s' --ip '%s' --port %d --ringing 1 --codec '%s' --sampleRate %u --audioScenario %s 2> /dev/null &",
				agora_command, argsObject.token, argsObject.channelId, argsObject.uid, agora_ip_address,
				(incoming_agora_fs_object.fs_port + 1), codec_name, sample_rate, audio_scenario);
			} else {
				snprintf(command, sizeof(command) - 1, "%s --token '%s' --channelId '%s' --userId '%s' --ip '%s' --port %d --ringing 1 --codec '%s' --sampleRate %u 2> /dev/null &",
				agora_command, argsObject.token, argsObject.channelId, argsObject.uid, agora_ip_address,
				(incoming_agora_fs_object.fs_port + 1), codec_name, sample_rate);
			}
		} else {
			if (strlen(sdk_options) > 0 && strlen(audio_scenario) > 0) {
				snprintf(command, sizeof(command) - 1, "%s --token '%s' --channelId '%s' --userId '%s' --ip '%s' --port %d --ringing 1 --codec '%s' --sampleRate %u --audioScenario %s --sdkOptions '%s' > /tmp/ag%d.log 2>&1  &",
				agora_command, argsObject.token, argsObject.channelId, argsObject.uid, agora_ip_address,
				(incoming_agora_fs_object.fs_port + 1), codec_name, sample_rate, audio_scenario, sdk_options, (incoming_agora_fs_object.fs_port + 1));
			} else if (strlen(sdk_options) > 0) {
				snprintf(command, sizeof(command) - 1, "%s --token '%s' --channelId '%s' --userId '%s' --ip '%s' --port %d --ringing 1 --codec '%s' --sampleRate %u --sdkOptions '%s' > /tmp/ag%d.log 2>&1  &",
				agora_command, argsObject.token, argsObject.channelId, argsObject.uid, agora_ip_address,
				(incoming_agora_fs_object.fs_port + 1), codec_name, sample_rate, sdk_options, (incoming_agora_fs_object.fs_port + 1));
			} else if (strlen(audio_scenario) > 0) {
				snprintf(command, sizeof(command) - 1, "%s --token '%s' --channelId '%s' --userId '%s' --ip '%s' --port %d --ringing 1 --codec '%s' --sampleRate %u --audioScenario %s > /tmp/ag%d.log 2>&1  &",
				agora_command, argsObject.token, argsObject.channelId, argsObject.uid, agora_ip_address,
				(incoming_agora_fs_object.fs_port + 1), codec_name, sample_rate, audio_scenario, (incoming_agora_fs_object.fs_port + 1));
			} else {
				snprintf(command, sizeof(command) - 1, "%s --token '%s' --channelId '%s' --userId '%s' --ip '%s' --port %d --ringing 1 --codec '%s' --sampleRate %u > /tmp/ag%d.log 2>&1  &",
				agora_command, argsObject.token, argsObject.channelId, argsObject.uid, agora_ip_address,
				(incoming_agora_fs_object.fs_port + 1), codec_name, sample_rate, (incoming_agora_fs_object.fs_port + 1));
			}
		}
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Command %s\n", command);
		ret = system(command);
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "Reading Started here ret %d\n", ret);
	} else {
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO,
			"External bridge mode — skipping system() spawn\n");
	}

	/* ===== End Socket Setup and Bridge Spawning ===== */

	switch_read_audio_for_agora(&incoming_agora_fs_object, session, sockfd, &target_addr);
	update_end_event_to_agora(&incoming_agora_fs_object, sockfd, &target_addr);
	usleep(100000); // Waiting for 100 milling seconds to send the socket event		
	close(sockfd);
	if (!is_external_bridge) {
		free_udp_port(incoming_agora_fs_object.fs_port);
	}

	// Just add because if there is codec creation fails the other thread will stop properly
	incoming_agora_fs_object.is_running = 0;

	while(incoming_agora_fs_object.is_stopped == 0) {
		usleep(100000);
	}



	switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO, "DisConnecting to Agora.io token %s, uid %s, channel %s\n",
					  argv[2], argv[3], argv[4]);
}

SWITCH_MODULE_LOAD_FUNCTION(mod_agora_load)
{

	int i = 0;
	int start_port = 40000;
	int end_port = -1;
	switch_xml_t cfg, xml, profiles_tag, profile_tag, param, settings, tag;
	switch_event_t *params = NULL;
	switch_application_interface_t *app_interface;
	*module_interface = switch_loadable_module_create_module_interface(pool, modname);
	SWITCH_ADD_APP(app_interface, "agora", "agora", NULL, agora_function, NULL, SAF_NONE);

	switch_event_create(&params, SWITCH_EVENT_COMMAND);
	switch_assert(params);

	if (!(xml = switch_xml_open_cfg(mod_agora_cf_name, &cfg, NULL))) {
		switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_ERROR, "open of %s failed\n", mod_agora_cf_name);
	} else {
		if ((settings = switch_xml_child(cfg, "settings"))) {
			for (param = switch_xml_child(settings, "param"); param; param = param->next) {
				char *var = (char *)switch_xml_attr_soft(param, "name");
				char *val = (char *)switch_xml_attr_soft(param, "value");

				if (!strcmp(var, "start_port")) {
					start_port = atoi(val);
				} else if (!strcmp(var, "end_port")) {
					end_port = atoi(val);
				} else if (!strcmp(var, "command")) {
					agora_command = strdup(val);
				} else if (!strcmp(var, "ip")) {
					agora_ip_address = strdup(val);
				}
			}
		}
	}

	switch_log_printf(SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO,
					  "Config details start_port %d, end_port %d, agora_command %s, agora_ip_address %s\n", start_port,
					  end_port, agora_command, agora_ip_address);

	if (agora_command == NULL) { agora_command = strdup(AGORA_COMMAND); }

	if (agora_ip_address == NULL) { agora_ip_address = strdup(AGORA_ADDRESS); }

	if (start_port != -1 && end_port != -1) {
		int total_ports = end_port - start_port;
		if (total_ports > 0 && total_ports < sizeof(port_usage)) { port_count = total_ports/2; }
	}

	switch_log_printf(
		SWITCH_CHANNEL_LOG, SWITCH_LOG_INFO,
		"Config details start_port %d, end_port %d, agora_command %s, agora_ip_address %s, port_count %d\n", start_port,
		end_port, agora_command, agora_ip_address, port_count);

	for (i = 0; i < port_count; i++) {
		port_usage[i].fs_port = start_port;
		start_port++;
		port_usage[i].agora_port = start_port;
		start_port++;
		port_usage[i].use = 0;
		port_usage[i].is_previously_used = 0;
	}

	switch_mutex_init(&port_mutex, SWITCH_MUTEX_NESTED, pool);

	return SWITCH_STATUS_SUCCESS;
}

SWITCH_MODULE_SHUTDOWN_FUNCTION(mod_agora_shutdown) { return SWITCH_STATUS_SUCCESS; }

SWITCH_MODULE_RUNTIME_FUNCTION(mod_agora_runtime) { return SWITCH_STATUS_TERM; }

/* For Emacs:
 * Local Variables:
 * mode:c
 * indent-tabs-mode:t
 * tab-width:4
 * c-basic-offset:4
 * End:
 * For VIM:
 * vim:set softtabstop=4 shiftwidth=4 tabstop=4 noet:
 */
