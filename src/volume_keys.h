#ifndef VOLUME_KEYS_H
#define VOLUME_KEYS_H

int volume_keys_watch(const char *device_uid, const char *jack_uid, const char *speakers_uid);
int volume_keys_request_access(void);

#endif
