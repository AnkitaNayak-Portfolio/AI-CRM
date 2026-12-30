import nodemailer, { Transporter } from "nodemailer";

export interface SmtpConfig {
  host: string;
  port: number;
  user: string;
  pass: string;
  encryption?: string;
  from?: string;
}

export function getEnvSmtpConfig(): SmtpConfig | null {
  const host = (process.env.SMTP_HOST || "").trim();
  const user = (process.env.SMTP_USER || "").trim();
  const pass = process.env.SMTP_PASS || "";
  if (!host || !user || !pass) {
    return null;
  }
  const port = parseInt(process.env.SMTP_PORT || "465", 10) || 465;
  const encryption = (
    process.env.SMTP_ENCRYPTION || (port === 465 ? "SSL/TLS" : "STARTTLS")
  ).trim();
  const from = (process.env.SMTP_FROM || user).trim();
  return { host, port, user, pass, encryption, from };
}

export function normalizeSmtpConfig(input?: Partial<{
  smtpHost: string;
  smtpPort: string | number;
  smtpUser: string;
  smtpPass: string;
  smtpEncryption: string;
  from: string;
}>): SmtpConfig | null {
  const envCfg = getEnvSmtpConfig();
  const host = (input?.smtpHost || envCfg?.host || "").trim();
  const user = (input?.smtpUser || envCfg?.user || "").trim();
  const pass = input?.smtpPass || envCfg?.pass || "";
  if (!host || !user || !pass) {
    return null;
  }
  const portRaw = input?.smtpPort ?? envCfg?.port ?? 465;
  const port = typeof portRaw === "number" ? portRaw : parseInt(String(portRaw), 10) || 465;
  const encryption = (
    input?.smtpEncryption ||
    envCfg?.encryption ||
    (port === 465 ? "SSL/TLS" : "STARTTLS")
  ).trim();
  const from = (input?.from || envCfg?.from || user).trim();
  return { host, port, user, pass, encryption, from };
}

export function createSmtpTransporter(config: SmtpConfig): Transporter {
  const enc = (config.encryption || "").toUpperCase();
  const isSsl = enc === "SSL/TLS" || (config.port === 465 && enc !== "STARTTLS" && !enc.startsWith("NONE"));
  const isStartTls = enc === "STARTTLS" || (config.port === 587 && !isSsl && !enc.startsWith("NONE"));

  return nodemailer.createTransport({
    host: config.host,
    port: config.port,
    secure: isSsl,
    requireTLS: isStartTls,
    auth: {
      user: config.user,
      pass: config.pass,
    },
    connectionTimeout: 10000,
    greetingTimeout: 10000,
    socketTimeout: 15000,
  });
}

export async function verifySmtpConnection(config: SmtpConfig): Promise<void> {
  const transporter = createSmtpTransporter(config);
  await transporter.verify();
}

export interface SendEmailOptions {
  to: string;
  subject: string;
  text: string;
  html?: string;
  config?: SmtpConfig;
}

export async function sendEmail(options: SendEmailOptions) {
  const config = options.config || getEnvSmtpConfig();
  if (!config) {
    throw new Error("SMTP is not configured. Set SMTP_HOST, SMTP_USER, and SMTP_PASS.");
  }
  const transporter = createSmtpTransporter(config);
  return transporter.sendMail({
    from: config.from || config.user,
    to: options.to,
    subject: options.subject,
    text: options.text,
    html: options.html,
  });
}
