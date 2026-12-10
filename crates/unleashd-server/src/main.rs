use clap::Parser;
use std::path::PathBuf;
use tracing_subscriber::EnvFilter;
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

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .init();

    let cli = Cli::parse();
    let config = ServerConfig::from_env(cli.host, cli.port, cli.client_dist);
    if let Err(err) = unleashd_server::serve(config).await {
        tracing::error!(error = %err, "unleashd-server exited with error");
        std::process::exit(1);
    }
}
