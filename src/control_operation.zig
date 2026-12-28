/// Closed mux-control vocabulary shared by wire framing and receipt validation.
pub const Operation = enum(u8) {
    split = 1,
    window_create = 2,
    window_select = 3,
    window_rename = 4,
    window_close = 5,
    pane_send_keys = 6,
    window_list = 7,
    pane_focus = 8,
    pane_close = 9,
    pane_list = 10,
    session_detach = 11,
    pane_resize = 12,
    session_inspect = 13,
    session_delete = 14,
    pane_resolve = 15,
    pane_run = 16,
    pane_run_status = 17,
    pane_capture = 18,
    window_run = 19,
    pane_reap = 20,
    window_report = 21,
    window_reports = 22,

    pub fn retrySupported(self: Operation) bool {
        return switch (self) {
            .split, .window_create, .window_select, .window_rename, .window_close, .pane_focus, .pane_close, .pane_resize => true,
            else => false,
        };
    }
};
