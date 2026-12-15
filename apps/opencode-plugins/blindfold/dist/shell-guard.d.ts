/**
 * Shell guard: refuses commands that would print credential files, secret-manager values or keychain secrets to the
 * terminal, where the value would land in the transcript. Commands are tokenised (quotes, escapes, redirections,
 * pipelines, substitutions and heredocs), so quoted text or a heredoc that merely mentions a command is not refused.
 */
export interface ShellGuardOptions {
    readonly blockKeychain: boolean;
    readonly blockCredentialFiles: boolean;
}
export declare function shellRefusal(command: string, options: ShellGuardOptions): string | undefined;
