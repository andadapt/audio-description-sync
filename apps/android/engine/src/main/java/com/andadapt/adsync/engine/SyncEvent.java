package com.andadapt.adsync.engine;

/** One entry in the sync log. The fields match the iPhone app's log. */
public final class SyncEvent {
    /** When, on the caller's clock (seconds), and in seconds of sound heard. */
    public final double wall, micTime;
    /** lookup, lock, track, coast, lost, paused, resync, gap, advert, speed or chirp. */
    public final String kind;
    /** searching, locked or doubtful; for a speed event, the variant's name. */
    public final String state;
    /** Whether it's safe to play narration at this moment. */
    public final boolean confident;
    /** Episode number in the catalog, or -1. */
    public final int episode;
    /** Soundtrack time now. NaN if not known, as for the next two. */
    public final double position;
    public final int votes;                 // -1 if there were none to count
    public final double verify;
    /** Soundtrack seconds per real second. */
    public final double rate;

    SyncEvent(double wall, double micTime, String kind, String state, boolean confident, int episode,
              double position, int votes, double verify, double rate) {
        this.wall = wall;
        this.micTime = micTime;
        this.kind = kind;
        this.state = state;
        this.confident = confident;
        this.episode = episode;
        this.position = position;
        this.votes = votes;
        this.verify = verify;
        this.rate = rate;
    }
}
