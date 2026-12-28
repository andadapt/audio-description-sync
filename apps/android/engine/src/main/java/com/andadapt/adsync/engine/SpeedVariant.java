package com.andadapt.adsync.engine;

import java.util.Arrays;
import java.util.Collections;
import java.util.List;

/**
 * What must be done to the TV's sound to make it like the soundtrack. Films made at 23.976 frames a
 * second are often sped up to 25 for European TV, with the pitch raised too or put back. So the TV and
 * the soundtrack can each be: original, sped up (higher pitch), or sped up (same pitch).
 * A port from apps/ios/Shared/SpeedMatch.swift.
 */
public final class SpeedVariant {
    static final double PAL_SPEEDUP = 25.0 / (24000.0 / 1001.0);

    /** For the log and for remembering it per title; the same words as the iPhone app. */
    public final String name;
    /** Soundtrack seconds that pass per real second. */
    public final double rate;
    /** The TV's pitch is multiplied by this. */
    public final double pitch;

    private SpeedVariant(String name, double rate, double pitch) {
        this.name = name;
        this.rate = rate;
        this.pitch = pitch;
    }

    public static final SpeedVariant NORMAL = new SpeedVariant("normal", 1, 1);

    /** Every combination of TV version and soundtrack version, NORMAL first. */
    public static final List<SpeedVariant> ALL = Collections.unmodifiableList(Arrays.asList(
            NORMAL,
            new SpeedVariant("TV faster, same pitch", PAL_SPEEDUP, 1),
            new SpeedVariant("TV faster, TV pitch higher", PAL_SPEEDUP, 1 / PAL_SPEEDUP),
            new SpeedVariant("same speed, soundtrack pitch higher", 1, PAL_SPEEDUP),
            new SpeedVariant("same speed, TV pitch higher", 1, 1 / PAL_SPEEDUP),
            new SpeedVariant("soundtrack faster, soundtrack pitch higher", 1 / PAL_SPEEDUP, PAL_SPEEDUP),
            new SpeedVariant("soundtrack faster, same pitch", 1 / PAL_SPEEDUP, 1)));

    /** The variant with this name, or NORMAL. */
    public static SpeedVariant named(String name) {
        for (SpeedVariant v : ALL) if (v.name.equals(name)) return v;
        return NORMAL;
    }
}
