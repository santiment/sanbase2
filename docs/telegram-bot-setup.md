## Sanbase Telegram Bot Setup

1. To create a new telegram bot, you need to use the chat API of BotFather. You can start a chat [here](https://telegram.me/botfather).

2. Send the `/newbot` command and then you will be asked for a display name and a username. That's it, now you will be sent an access token.

3. Add the following to `.env.dev`:

```bash
TELEGRAM_NOTIFICATAIONS_BOT_USERNAME="your_bot_username_here"
TELEGRAM_SIGNALS_BOT_TOKEN="your_access_token_here"
TELEGRAM_ENDPOINT_RANDOM_STRING="any_random_string"
```

These are the three values `Sanbase.Telegram` reads (see `config/notifications_config.exs`).

4. You need to have authentication setup and be able to login on `localhost:4000/auth/google`.

5. Now get your telegram link trough graphiql:
```graphql
{
  getTelegramDeepLink
}
```

6. Go to the link you got from the query result, press send message and that should navigate you to Telegram and send the /start command.

7. You should be able to manually send messages to yourself trough the bot now.
```elixir
{:ok, user} = User.by_email("your_sanbase@email.here")
user |> Repo.preload(:user_settings) |> Sanbase.Telegram.send_message("hello there")
```
