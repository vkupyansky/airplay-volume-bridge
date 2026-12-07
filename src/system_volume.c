#define _POSIX_C_SOURCE 200809L

#include <AudioToolbox/AudioHardwareService.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "system_volume.h"

static _Thread_local char last_error[256];

const char *system_volume_error(void) {
    return last_error;
}

static int fail(const char *message) {
    (void)snprintf(last_error, sizeof(last_error), "%s", message);
    return 1;
}

static const AudioObjectPropertyAddress volume_property = {
    .mSelector = kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
    .mScope = kAudioDevicePropertyScopeOutput,
    .mElement = kAudioObjectPropertyElementMain,
};

static const AudioObjectPropertyAddress mute_property = {
    .mSelector = kAudioDevicePropertyMute,
    .mScope = kAudioDevicePropertyScopeOutput,
    .mElement = kAudioObjectPropertyElementMain,
};

static const AudioObjectPropertyAddress composition_property = {
    .mSelector = kAudioAggregateDevicePropertyComposition,
    .mScope = kAudioObjectPropertyScopeGlobal,
    .mElement = kAudioObjectPropertyElementMain,
};

static const AudioObjectPropertyAddress active_members_property = {
    .mSelector = kAudioAggregateDevicePropertyActiveSubDeviceList,
    .mScope = kAudioObjectPropertyScopeGlobal,
    .mElement = kAudioObjectPropertyElementMain,
};

typedef struct {
    AudioDeviceID device;
    AudioDeviceID *members;
    SystemVolumeState *before;
    size_t count;
} VolumeGroup;

static const struct timespec confirm_delay = {
    .tv_sec = 0, .tv_nsec = 2000000,
};
enum { confirm_attempts = 5 };

static int report_error(const char *operation, OSStatus status) {
    (void)snprintf(last_error, sizeof(last_error), "%s: OSStatus=%" PRId32,
                   operation, (int32_t)status);
    return 1;
}

static int default_output(AudioDeviceID *device) {
    const AudioObjectPropertyAddress property = {
        .mSelector = kAudioHardwarePropertyDefaultOutputDevice,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain,
    };
    UInt32 size = (UInt32)sizeof(*device);
    const OSStatus status = AudioObjectGetPropertyData(
        kAudioObjectSystemObject, &property, 0, NULL, &size, device);
    if (status != noErr) {
        return report_error("Не удалось получить устройство вывода", status);
    }
    if (size != sizeof(*device) || *device == kAudioObjectUnknown) {
        return fail("Системное устройство вывода недоступно");
    }
    return 0;
}

static int read_property(AudioDeviceID device,
                         const AudioObjectPropertyAddress *property,
                         void *value, UInt32 expected_size,
                         const char *operation) {
    UInt32 size = expected_size;
    const OSStatus status = AudioObjectGetPropertyData(
        device, property, 0, NULL, &size, value);
    if (status != noErr) {
        return report_error(operation, status);
    }
    if (size != expected_size) {
        (void)snprintf(last_error, sizeof(last_error), "%s: неверный размер свойства", operation);
        return 1;
    }
    return 0;
}

static int read_state(AudioDeviceID device, SystemVolumeState *state) {
    Float32 volume = 0.0F;
    UInt32 muted = 0;
    if (read_property(device, &volume_property, &volume, (UInt32)sizeof(volume),
                      "Не удалось прочитать громкость") != 0 ||
        read_property(device, &mute_property, &muted, (UInt32)sizeof(muted),
                      "Не удалось прочитать состояние mute") != 0) {
        return 1;
    }
    if (!isfinite(volume) || volume < 0.0F || volume > 1.0F || muted > 1) {
        return fail("Устройство вернуло неверное состояние громкости");
    }
    *state = (SystemVolumeState){
        .device_id = device, .volume = volume, .muted = muted != 0,
    };
    return 0;
}

static bool is_multi_output(AudioDeviceID device) {
    if (AudioObjectHasProperty(device, &volume_property) ||
        !AudioObjectHasProperty(device, &composition_property)) {
        return false;
    }
    CFDictionaryRef composition = NULL;
    if (read_property(device, &composition_property, &composition,
                      (UInt32)sizeof(composition),
                      "Не удалось прочитать состав устройства вывода") != 0 ||
        composition == NULL) {
        return false;
    }
    const CFTypeRef value = CFDictionaryGetValue(
        composition, CFSTR(kAudioAggregateDeviceIsStackedKey));
    int stacked = 0;
    if (value != NULL && CFGetTypeID(value) == CFNumberGetTypeID()) {
        (void)CFNumberGetValue(value, kCFNumberIntType, &stacked);
    } else if (value != NULL && CFGetTypeID(value) == CFBooleanGetTypeID()) {
        stacked = CFBooleanGetValue(value);
    }
    CFRelease(composition);
    return stacked == 1;
}

static void release_group(VolumeGroup *group) {
    free(group->before);
    free(group->members);
}

static int read_members(AudioDeviceID device, AudioDeviceID **members, size_t *count) {
    UInt32 size = 0;
    const OSStatus status = AudioObjectGetPropertyDataSize(
        device, &active_members_property, 0, NULL, &size);
    if (status != noErr) {
        return report_error("Не удалось получить активные аудиовыходы", status);
    }
    if (size == 0 || size % sizeof(AudioDeviceID) != 0) {
        return fail("У общего устройства нет активных аудиовыходов");
    }
    AudioDeviceID *list = malloc(size);
    if (list == NULL) {
        return fail("Недостаточно памяти для списка аудиовыходов");
    }
    if (read_property(device, &active_members_property, list, size,
                      "Не удалось прочитать активные аудиовыходы") != 0) {
        free(list);
        return 1;
    }
    *members = list;
    *count = size / sizeof(*list);
    return 0;
}

static int read_group(VolumeGroup *group, SystemVolumeState *state) {
    if (read_members(group->device, &group->members, &group->count) != 0) {
        return 1;
    }
    group->before = calloc(group->count, sizeof(*group->before));
    if (group->before == NULL) {
        return fail("Недостаточно памяти для текущих настроек громкости");
    }
    SystemVolumeState summary = {.device_id = group->device, .muted = true};
    for (size_t i = 0; i < group->count; ++i) {
        SystemVolumeState *member = &group->before[i];
        if (read_state(group->members[i], member) != 0) {
            return 1;
        }
        summary.volume = fmax(summary.volume, member->volume);
        summary.muted = summary.muted && member->muted;
    }
    *state = summary;
    return 0;
}

static int read_default_state(SystemVolumeState *state, bool group_only) {
    if (state == NULL) {
        return fail("Не передан результат чтения системной громкости");
    }
    AudioDeviceID device = kAudioObjectUnknown;
    if (default_output(&device) != 0) {
        return 1;
    }
    if (!is_multi_output(device)) {
        return group_only ? fail("Общий выход не выбран") : read_state(device, state);
    }
    VolumeGroup group = {.device = device};
    const int result = read_group(&group, state);
    release_group(&group);
    return result;
}

int system_volume_read(SystemVolumeState *state) {
    return read_default_state(state, false);
}

int system_volume_read_group(SystemVolumeState *state) {
    return read_default_state(state, true);
}

static int require_writable(AudioDeviceID device,
                            const AudioObjectPropertyAddress *property,
                            const char *operation) {
    Boolean writable = false;
    const OSStatus status = AudioObjectIsPropertySettable(device, property, &writable);
    if (status != noErr) {
        return report_error(operation, status);
    }
    if (!writable) {
        (void)snprintf(last_error, sizeof(last_error), "%s: свойство недоступно для записи", operation);
        return 1;
    }
    return 0;
}

static int write_property(AudioDeviceID device,
                          const AudioObjectPropertyAddress *property,
                          const void *value, UInt32 size,
                          const char *operation) {
    const OSStatus status = AudioObjectSetPropertyData(
        device, property, 0, NULL, size, value);
    return status == noErr ? 0 : report_error(operation, status);
}

static int confirm_state(AudioDeviceID device, const SystemVolumeState *expected,
                         SystemVolumeState *actual) {
    // короткое ожидание допускает асинхронное применение, не задерживая поток на секунду
    for (unsigned int attempt = 0; attempt < confirm_attempts; ++attempt) {
        if (read_state(device, actual) != 0) {
            return 1;
        }
        if (actual->muted == expected->muted &&
            fabs(actual->volume - expected->volume) <= 0.01) {
            return 0;
        }
        if (attempt + 1 < confirm_attempts && nanosleep(&confirm_delay, NULL) != 0) {
            return fail("Ожидание подтверждения громкости прервано");
        }
    }
    (void)snprintf(last_error, sizeof(last_error),
                   "Устройство не подтвердило изменение: volume=%.9g, muted=%s",
                   actual->volume, actual->muted ? "true" : "false");
    return 1;
}

static int require_current_device(AudioDeviceID device) {
    AudioDeviceID current = kAudioObjectUnknown;
    if (default_output(&current) != 0) {
        return 1;
    }
    return current == device ? 0 : fail("Устройство вывода изменилось, повторите действие");
}

static int prepare_member(AudioDeviceID device, bool muted) {
    if (require_writable(device, &mute_property, "Нельзя изменить состояние mute") != 0) {
        return 1;
    }
    return muted ? 0 : require_writable(device, &volume_property,
                                        "Нельзя изменить системную громкость");
}

static int write_volume(AudioDeviceID device, double requested_volume) {
    const Float32 volume = (Float32)requested_volume;
    return write_property(device, &volume_property, &volume, (UInt32)sizeof(volume),
                          "Не удалось изменить громкость");
}

static int write_mute(AudioDeviceID device, bool requested_mute) {
    const UInt32 muted = requested_mute ? 1U : 0U;
    return write_property(device, &mute_property, &muted, (UInt32)sizeof(muted),
                          "Не удалось изменить mute");
}

static int apply_single(AudioDeviceID device, const VolumeValue *request,
                        SystemVolumeState *actual) {
    SystemVolumeState expected = {0};
    if (read_state(device, &expected) != 0 ||
        prepare_member(device, request->muted) != 0 ||
        require_current_device(device) != 0) {
        return 1;
    }
    if (!request->muted) {
        if (write_volume(device, request->volume) != 0) {
            return 1;
        }
        expected.volume = (Float32)request->volume;
    }
    if (write_mute(device, request->muted) != 0) {
        return 1;
    }
    expected.muted = request->muted;
    return confirm_state(device, &expected, actual);
}

static int require_current_group(const VolumeGroup *group) {
    if (require_current_device(group->device) != 0) {
        return 1;
    }
    AudioDeviceID *members = NULL;
    size_t count = 0;
    if (read_members(group->device, &members, &count) != 0) {
        return 1;
    }
    const bool same = count == group->count &&
                      memcmp(members, group->members, count * sizeof(*members)) == 0;
    free(members);
    return same ? 0 : fail("Состав общего выхода изменился, повторите действие");
}

static double adjusted_volume(double previous, double delta) {
    return fmin(1.0, fmax(0.0, previous + delta));
}

static int confirm_group(const VolumeGroup *group, double delta, bool muted,
                         SystemVolumeState *actual) {
    // Встроенные аудиовыходы могут округлить уровень до одной из 16 ступеней.
    const double tolerance = 1.0 / 16.0 - 0.0001;
    for (unsigned int attempt = 0; attempt < confirm_attempts; ++attempt) {
        SystemVolumeState summary = {.device_id = group->device, .muted = muted};
        bool confirmed = true;
        for (size_t i = 0; i < group->count; ++i) {
            SystemVolumeState member = {0};
            if (read_state(group->members[i], &member) != 0) {
                return 1;
            }
            const double expected = adjusted_volume(group->before[i].volume, delta);
            confirmed = confirmed && (member.muted == muted) &&
                        (muted || fabs(member.volume - expected) < tolerance);
            summary.volume = fmax(summary.volume, member.volume);
        }
        if (confirmed) {
            if (require_current_group(group) != 0) {
                return 1;
            }
            *actual = summary;
            return 0;
        }
        if (attempt + 1 < confirm_attempts && nanosleep(&confirm_delay, NULL) != 0) {
            return fail("Ожидание подтверждения громкости прервано");
        }
    }
    return fail("Общий выход не подтвердил изменение громкости");
}

static void restore_group(const VolumeGroup *group, size_t count, bool volume_changed) {
    char error[sizeof(last_error)];
    memcpy(error, last_error, sizeof(error));
    bool restored = true;
    for (size_t i = 0; i < count; ++i) {
        const SystemVolumeState *before = &group->before[i];
        if (volume_changed && write_volume(before->device_id, before->volume) != 0) {
            restored = false;
        }
        if (write_mute(before->device_id, before->muted) != 0) {
            restored = false;
        }
    }
    (void)snprintf(last_error, sizeof(last_error), "%s%s", error,
                   restored ? "" : ". Не удалось полностью восстановить громкость");
}

static int update_group(VolumeGroup *group, const VolumeValue *request,
                        SystemVolumeState *actual) {
    SystemVolumeState previous = {0};
    if (read_group(group, &previous) != 0) {
        return 1;
    }
    // На нижней отметке сохраняем баланс выходов через mute.
    const bool muted = request->muted || request->volume == 0.0;
    const double delta = request->volume - previous.volume;
    for (size_t i = 0; i < group->count; ++i) {
        if (prepare_member(group->members[i], muted) != 0) {
            return 1;
        }
    }
    if (require_current_group(group) != 0) {
        return 1;
    }
    for (size_t i = 0; i < group->count; ++i) {
        const SystemVolumeState *before = &group->before[i];
        if ((!muted && write_volume(before->device_id, adjusted_volume(before->volume, delta)) != 0) ||
            write_mute(before->device_id, muted) != 0) {
            restore_group(group, i + 1, !muted);
            return 1;
        }
    }
    if (confirm_group(group, delta, muted, actual) != 0) {
        restore_group(group, group->count, !muted);
        return 1;
    }
    return 0;
}

static int apply_default_state(const VolumeValue *request, SystemVolumeState *actual,
                               uint32_t expected_device_id, bool group_only) {
    if (request == NULL || actual == NULL || !isfinite(request->volume) ||
        request->volume < 0.0 || request->volume > 1.0) {
        return fail("Неверный запрос системной громкости");
    }
    AudioDeviceID device = kAudioObjectUnknown;
    if (default_output(&device) != 0) {
        return 1;
    }
    if (group_only && device != expected_device_id) {
        return fail("Устройство вывода изменилось, повторите действие");
    }
    if (!is_multi_output(device)) {
        return group_only ? fail("Общий выход не выбран") : apply_single(device, request, actual);
    }
    VolumeGroup group = {.device = device};
    const int result = update_group(&group, request, actual);
    release_group(&group);
    return result;
}

int system_volume_apply(const VolumeValue *request, SystemVolumeState *actual) {
    return apply_default_state(request, actual, kAudioObjectUnknown, false);
}

int system_volume_apply_group(const VolumeValue *request, uint32_t expected_device_id,
                              SystemVolumeState *actual) {
    return apply_default_state(request, actual, expected_device_id, true);
}
