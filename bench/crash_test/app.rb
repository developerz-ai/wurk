# frozen_string_literal: true

# The job of the crash test (docs/crash-test.md): draw one ticket as a PDF with its
# QR code and mail it. It does not know about the crashes.

require 'wurk'
require 'net/smtp'
require 'net/http'
require 'json'
require 'prawn'
require 'rqrcode'

Prawn::Fonts::AFM.hide_m17n_warning = true
NOTE = lambda do |what, seat|
  File.open('/out/jobs.log', 'a') { |f| f.syswrite("#{(Time.now.to_f * 1000).round} #{Process.pid} #{what} #{seat}\n") }
end

class TicketMail
  include Sidekiq::Job

  SEARCH = 'http://mailbox:8025/api/v1/search?limit=1&query=to%%3Aseat%d%%40hall.example'

  def perform(seat)
    NOTE.call('start', seat)
    return NOTE.call('skip', seat) if sent?(seat)

    text = mail(seat, ticket(seat))
    Net::SMTP.start('mailbox', 1025) do |smtp|
      smtp.send_message(text, 'tickets@hall.example', "seat#{seat}@hall.example")
    end
    NOTE.call('sent', seat)
  end

  private

  # CHECK=ask: ask the mailbox whether it has a mail for this seat. Without it the job looks nowhere.
  def sent?(seat)
    return false unless ENV['CHECK'] == 'ask'

    JSON.parse(Net::HTTP.get(URI(format(SEARCH, seat))))['messages_count'].positive?
  end

  def mail(seat, pdf)
    boundary = "ticket-#{seat}"
    <<~MAIL.gsub("\n", "\r\n")
      From: tickets@hall.example
      To: seat#{seat}@hall.example
      Subject: Seat #{seat}
      MIME-Version: 1.0
      Content-Type: multipart/mixed; boundary="#{boundary}"

      --#{boundary}
      Content-Type: text/plain

      Your ticket for seat #{seat}.
      --#{boundary}
      Content-Type: application/pdf; name="seat-#{seat}.pdf"
      Content-Transfer-Encoding: base64

      #{[pdf].pack('m')}
      --#{boundary}--
    MAIL
  end

  def ticket(seat)
    code = RQRCode::QRCode.new("hall.example/seat/#{seat}", level: :m)
    Prawn::Document.new(page_size: 'A6') do |doc|
      doc.text "Seat #{seat}", size: 32
      side = 180.0 / code.modules.size
      code.modules.each_with_index { |row, y| draw_row(doc, row, side, 240 - (y * side)) }
    end.render
  end

  def draw_row(doc, row, side, top)
    x = 0
    row.chunk_while { |a, b| a == b }.each do |run|
      doc.fill_rectangle([x * side, top], side * run.size, side) if run[0]
      x += run.size
    end
  end
end
