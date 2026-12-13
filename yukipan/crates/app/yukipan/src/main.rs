//! YukiPan 服务端二进制: 入口、子命令分发与退出码。

use std::process::ExitCode;

#[tokio::main]
async fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let result = match args.as_slice() {
        // 默认即 serve; 服务生命周期归 systemd (systemctl), 不做 start/stop 子命令。
        [] | ["serve"] => yukipan_core::run().await,
        ["user", "add", username] => yukipan_core::user_add(username).await,
        ["user", "passwd", username] => yukipan_core::user_passwd(username).await,
        ["user", "list"] => yukipan_core::user_list().await,
        ["thumbs", "rebuild"] => yukipan_core::thumbs_rebuild(false).await,
        ["thumbs", "rebuild", "--force"] => yukipan_core::thumbs_rebuild(true).await,
        ["gc"] => yukipan_core::gc().await,
        ["quota", "reconcile"] => yukipan_core::quota_reconcile().await,
        _ => {
            eprintln!("用法:");
            eprintln!("  yukipan [serve]                  运行 HTTP 服务 (默认, 由 systemd 拉起)");
            eprintln!("  yukipan user add <用户名>        交互式建用户");
            eprintln!("  yukipan user passwd <用户名>     重置用户密码并注销旧会话");
            eprintln!("  yukipan user list                列出全部用户");
            eprintln!("  yukipan thumbs rebuild [--force] 补生成或强制重建图床缩略图及 EXIF 宽高");
            eprintln!("  yukipan gc                       清理滞留 tmp、孤儿 blob 与私有缩略图缓存");
            eprintln!("  yukipan quota reconcile          重算并校准三空间配额账本");
            return ExitCode::from(2);
        }
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("yukipan: {e}");
            ExitCode::FAILURE
        }
    }
}
