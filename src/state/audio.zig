pub const Audio = struct {
    volume_pct: u8,
    muted: bool,

    pub const full: Audio = .{ .volume_pct = 100, .muted = false };
    pub const sample: Audio = .{ .volume_pct = 35, .muted = true };

    pub fn check(a: Audio) ?[]const u8 {
        return if (a.volume_pct > 100) "volume_pct is over 100" else null;
    }
};
