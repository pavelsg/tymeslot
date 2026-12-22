# Booking email branding

In the dashboard, open **Profile** and find **Booking email branding**. You can set a name, accent colour and logo for booking confirmations, reminders, cancellations and rescheduling messages that Tymeslot sends for your bookings.

The settings apply across your booking pages. Use **Preview confirmation** to see a sample before saving. The preview sends no email and uses sample booking details.

Each field can inherit its default independently. The name and logo inherit the instance's email branding. The accent inherits the booking page's custom colour, where available, or the instance's email accent. Clearing the name or accent restores inheritance. Removing your logo restores the instance logo.

Choose a PNG, JPEG or WebP logo up to 1 MiB. Tymeslot resizes it to fit within 400 × 400 pixels and attaches the resulting PNG inline. If a WebP contains animation, the first frame is used.

The email sender, From address and Reply-To follow the existing [custom sender rules](CUSTOM_SENDER.md). Password resets, account and security notifications continue to use instance branding. Queued booking emails use the settings in effect when they render.
