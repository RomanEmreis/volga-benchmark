use volga::App;

const PLAINTEXT: &str = "Hello, World!";

#[tokio::main]
async fn main() -> std::io::Result<()> {
    let mut app = App::new()
        .bind("0.0.0.0:7878")
        .with_no_delay()
        .without_greeter()
        .without_implicit_head();

    app.map_get("/plaintext", async || PLAINTEXT);

    app.run().await
}
