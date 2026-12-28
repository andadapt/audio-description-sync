package com.andadapt.adsync.engine;

import java.util.Locale;

/** Counts and prints checks, one plain line each. */
final class Check {
    private static int passed, failed;

    static void that(boolean ok, String what, Object... args) {
        if (ok) passed++; else failed++;
        System.out.println((ok ? "pass: " : "FAIL: ") + String.format(Locale.ROOT, what, args));
    }

    /** Prints the totals and ends the program, with an error if anything failed. */
    static void finish(String name) {
        System.out.println(name + ": " + passed + " passed, " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }
}
