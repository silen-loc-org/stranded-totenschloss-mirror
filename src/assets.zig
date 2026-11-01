//! Frontend files compiled into the binary, so the server ships as one file.

pub const index_html = @embedFile("web/index.html");
pub const app_js = @embedFile("web/app.js");
pub const style_css = @embedFile("web/style.css");
