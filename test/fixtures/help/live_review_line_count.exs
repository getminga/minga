use Minga.Config

command(
  :review_line_count,
  "Count lines for a review",
  [agent_help: true, requires_buffer: true],
  fn input ->
    with {:ok, text} <- Minga.API.content(input) do
      Minga.API.message("Review line count ran: #{length(String.split(text, "\n"))}")
    end
  end
)

bind(:normal, "SPC h z", :review_line_count, "Count lines for a review")
