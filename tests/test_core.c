#include "../SystemMonitor.h"

#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

static void assert_near(double a, double b, double eps) {
    assert(fabs(a - b) <= eps);
}

static void test_energy_unit_scale(void) {
    assert_near(mm_energy_unit_scale("J"), 1.0, 1e-12);
    assert_near(mm_energy_unit_scale("mJ"), 1e-3, 1e-12);
    assert_near(mm_energy_unit_scale("uJ"), 1e-6, 1e-12);
    assert_near(mm_energy_unit_scale("\xC2\xB5J"), 1e-6, 1e-12); // µJ UTF-8
    assert_near(mm_energy_unit_scale("nJ"), 1e-9, 1e-15);
    assert_near(mm_energy_unit_scale(""), 1e-3, 1e-12);
    assert_near(mm_energy_unit_scale(NULL), 1e-3, 1e-12);
}

static void test_ioreport_channel_kind(void) {
    assert(mm_ioreport_channel_kind("CPU Energy") == 1);
    assert(mm_ioreport_channel_kind("ECPU CPU Energy") == 1);
    assert(mm_ioreport_channel_kind("GPU Energy") == 2);
    assert(mm_ioreport_channel_kind("ANE0") == 3);
    assert(mm_ioreport_channel_kind("DRAM0") == 4);
    assert(mm_ioreport_channel_kind("GPU") == 5);
    assert(mm_ioreport_channel_kind("GPU SRAM") == 0);
    assert(mm_ioreport_channel_kind("Other") == 0);
    assert(mm_ioreport_channel_kind("") == 0);
    assert(mm_ioreport_channel_kind(NULL) == 0);
}

static void test_history_push(void) {
    double buf[MM_HISTORY_LEN];
    int count = 0;
    for (int i = 0; i < MM_HISTORY_LEN + 10; i++) {
        mm_history_push(buf, &count, (double)i);
    }
    assert(count == MM_HISTORY_LEN);
    assert_near(buf[0], 10.0, 1e-9);
    assert_near(buf[MM_HISTORY_LEN - 1], (double)(MM_HISTORY_LEN + 9), 1e-9);
}

static void test_natural_cmp(void) {
    assert(mm_natural_cmp("tdie2", "tdie10") < 0);
    assert(mm_natural_cmp("tdie10", "tdie2") > 0);
    assert(mm_natural_cmp("PMU tdie1", "pmu tdie1") == 0);
}

static void test_formatters_and_labels(void) {
    char buf[64];
    mm_format_rate(-5.0, buf, sizeof(buf));
    assert(strcmp(buf, "0 B/s") == 0);
    mm_format_rate(512.0, buf, sizeof(buf));
    assert(strcmp(buf, "512 B/s") == 0);
    mm_format_rate(2048.0, buf, sizeof(buf));
    assert(strcmp(buf, "2 KB/s") == 0);
    mm_format_rate(2.5 * 1048576.0, buf, sizeof(buf));
    assert(strcmp(buf, "2.5 MB/s") == 0);

    mm_format_proc_mem(256.0, buf, sizeof(buf));
    assert(strcmp(buf, "256M") == 0);
    mm_format_proc_mem(1536.0, buf, sizeof(buf));
    assert(strcmp(buf, "1.5G") == 0);

    assert(strcmp(mm_memory_pressure_label(MMMemoryPressureNormal), "Normal") == 0);
    assert(strcmp(mm_memory_pressure_label(MMMemoryPressureWarning), "Warning") == 0);
    assert(strcmp(mm_memory_pressure_label(MMMemoryPressureCritical), "Critical") == 0);

    assert(strcmp(mm_wifi_quality_label(false, false, 0), "Off") == 0);
    assert(strcmp(mm_wifi_quality_label(true, false, 0), "Disconnected") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -40), "Excellent") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -60), "Good") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -72), "Fair") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -85), "Weak") == 0);
}

static void test_clamp(void) {
    assert_near(mm_clamp(-5.0, 0.0, 100.0), 0.0, 1e-9);
    assert_near(mm_clamp(42.5, 0.0, 100.0), 42.5, 1e-9);
    assert_near(mm_clamp(150.0, 0.0, 100.0), 100.0, 1e-9);
    assert_near(mm_clamp(NAN, 0.0, 100.0), 0.0, 1e-9);
    assert_near(mm_clamp(INFINITY, 0.0, 100.0), 100.0, 1e-9);
    assert_near(mm_clamp(-INFINITY, 0.0, 100.0), 0.0, 1e-9);
}

static void test_edge_cases(void) {
    char buf[64];
    mm_format_rate(INFINITY, buf, sizeof(buf));
    assert(strcmp(buf, "0 B/s") == 0);
    mm_format_rate(NAN, buf, sizeof(buf));
    assert(strcmp(buf, "0 B/s") == 0);
    mm_format_proc_mem(INFINITY, buf, sizeof(buf));
    assert(strcmp(buf, "0M") == 0);
    // Unknown units must not guess a scale: mJ default, not microjoules.
    assert_near(mm_energy_unit_scale("kJ"), 1e-3, 1e-12);
    assert(mm_natural_cmp(NULL, NULL) == 0);
    assert(mm_natural_cmp(NULL, "a") < 0);
    assert(mm_natural_cmp("a", NULL) > 0);
    // Wi-Fi label boundaries are inclusive.
    assert(strcmp(mm_wifi_quality_label(true, true, -50), "Excellent") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -65), "Good") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -75), "Fair") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -76), "Weak") == 0);

    // Session byte formatter & NVMe data units -> TB conversion.
    mm_format_bytes(512, buf, sizeof(buf));
    assert(strcmp(buf, "512 B") == 0);
    mm_format_bytes(74 * 1024, buf, sizeof(buf));
    assert(strcmp(buf, "74 KB") == 0);
    mm_format_bytes(3 * 1048576 + 209715, buf, sizeof(buf));
    assert(strcmp(buf, "3.2 MB") == 0);
    mm_format_bytes(2ULL * 1073741824ULL, buf, sizeof(buf));
    assert(strcmp(buf, "2.00 GB") == 0);
    assert_near(mm_nvme_data_units_to_tb(10000000ULL, 0), 5.12, 1e-6);
}

int main(void) {
    test_energy_unit_scale();
    test_ioreport_channel_kind();
    test_history_push();
    test_natural_cmp();
    test_formatters_and_labels();
    test_clamp();
    test_edge_cases();
    printf("All MiniMonitor CoreHelpers unit tests passed.\n");
    return 0;
}
