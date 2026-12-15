use clap::Parser;
use std::path::PathBuf;
use tracing_subscriber::{EnvFilter, Layer};
use unleashd_server::config::ServerConfig;

#[derive(Debug, Parser)]
#[command(name = "unleashd-server", about = "Native Rust server for Unleashd / Buddies")]
struct Cli {
    #[arg(long, env = "HOST")]
    host: Option<String>,
    #[arg(long, env = "PORT")]
    port: Option<u16>,
    #[arg(long, env = "UNLEASHD_CLIENT_DIST")]
    client_dist: Option<PathBuf>,
}

fn main() {
    // A Gemini turn runs this binary as its ACP driver (agy_acp.rs), never as a server.
    let mut args = std::env::args().skip(1);
    if args.next().as_deref() == Some(unleashd_server::agy_acp::SUBCOMMAND) {
        std::process::exit(unleashd_server::agy_acp::main(&args.next().unwrap_or_default()));
    }
    serve();
}

#[tokio::main]
async fn serve() {
    use tracing_subscriber::layer::SubscriberExt;
    use tracing_subscriber::util::SubscriberInitExt;
    // The filter sits on the console layer only: ERROR events always reach the error journal.
    let console =
        tracing_subscriber::fmt::layer().with_filter(EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")));
    tracing_subscriber::registry().with(console).with(unleashd_server::error_journal::ErrorFeed).init();

    let cli = Cli::parse();
    let config = ServerConfig::from_env(cli.host, cli.port, cli.client_dist);
    if let Err(err) = unleashd_server::serve(config).await {
        tracing::error!(error = %err, "unleashd-server exited with error");
        std::process::exit(1);
    }
}
