defmodule SalixIM.Provider.LarkSuite.Emojis do
  @moduledoc """
  Standard Feishu and Lark reaction `emoji_type` tokens.

  Neither platform has an API that lists them. The list comes from the
  official "表情文案说明" page (`im-v1/message-reaction/emojis-introduce`),
  without the status and holiday-year tokens (`Status*`, `General*`,
  `18X`, `2022`). Tokens are case-sensitive: `Fire`, not `FIRE`.
  """

  @standard ~w(
    OK THUMBSUP THANKS MUSCLE FINGERHEART APPLAUSE FISTBUMP JIAYI DONE SMILE BLUSH LAUGH SMIRK
    LOL FACEPALM LOVE WINK PROUD WITTY SMART SCOWL THINKING SOB CRY ERROR NOSEPICK HAUGHTY SLAP
    SPITBLOOD TOASTED GLANCE DULL INNOCENTSMILE JOYFUL WOW TRICK YEAH ENOUGH TEARS EMBARRASSED
    KISS SMOOCH DROOL OBSESSED MONEY TEASE SHOWOFF COMFORT CLAP PRAISE STRIVE XBLUSH SILENT WAVE
    WHAT FROWN SHY DIZZY LOOKDOWN CHUCKLE WAIL CRAZY WHIMPER HUG BLUBBER WRONGED HUSKY SHHH SMUG
    ANGRY HAMMER SHOCKED TERROR PETRIFIED SKULL SWEAT SPEECHLESS SLEEP DROWSY YAWN SICK PUKE
    BETRAYED HEADSET EatingFood MeMeMe Sigh Typing Lemon Get LGTM OnIt OneSecond VRHeadset
    YouAreTheBest SALUTE SHAKE HIGHFIVE UPPERLEFT ThumbsDown SLIGHT TONGUE EYESCLOSED RoarForYou
    CALF BEAR BULL RAINBOWPUKE ROSE HEART PARTY LIPS BEER CAKE GIFT CUCUMBER Drumstick Pepper
    CANDIEDHAWS BubbleTea Coffee Yes No OKR CheckMark CrossMark MinusOne Hundred AWESOMEN Pin
    Alarm Loudspeaker Trophy Fire BOMB Music XmasTree Snowman XmasHat FIREWORKS REDPACKET FORTUNE
    LUCK FIRECRACKER StickyRiceBalls HEARTBROKEN POOP CLEAVER Soccer Basketball MoonRabbit
    Mooncake JubilantRabbit TV Movie Pumpkin BeamingFace Delighted ColdSweat FullMoonFace
    Partying GoGoGo ThanksFace SaluteFace Shrug ClownFace HappyDragon
  )

  # Reactions that say "got it, working on it" on a request for the bot.
  @receipts ~w(OnIt Typing Get OneSecond GoGoGo SALUTE)

  @doc "The standard `emoji_type` tokens a reaction may use."
  @spec standard() :: [String.t()]
  def standard, do: @standard

  @doc "The receipt reactions `receipt/1` picks from."
  @spec receipts() :: [String.t()]
  def receipts, do: @receipts

  @doc """
  The receipt reaction for one message: the same message always gets the
  same one, so a redelivery does not add a second.
  """
  @spec receipt(String.t()) :: String.t()
  def receipt(message_id) when is_binary(message_id),
    do: Enum.at(@receipts, :erlang.phash2(message_id, length(@receipts)))
end
