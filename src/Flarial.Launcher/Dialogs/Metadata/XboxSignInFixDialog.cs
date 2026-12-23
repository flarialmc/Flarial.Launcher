namespace Flarial.Launcher.Dialogs.Metadata;

sealed class XboxSignInFixDialog : MessageDialog<XboxSignInFixDialog>
{
    protected override string Title => "⚠️ Fix Xbox Sign-in";

    protected override string Message => @"Use this if you can't sign in to Minecraft while Xbox is down.

• Windows will ask to let PowerShell make changes. Choose Yes.
• Leave the new window open until you have signed in.
• It changes your hosts file and adds a certificate, then undoes both.

If you need help, join our Discord.";

    protected override string Primary => "Continue";
    protected override string Secondary => "Back";
}
