# frozen_string_literal: true

class EngagementsController < ApplicationController
  def index
    @engagements = Engagement.order(created_at: :desc)
  end

  def new
    @engagement = Engagement.new
  end

  def create
    @engagement = Engagement.new(engagement_params)
    if @engagement.save
      Engagements::Launcher.call(@engagement)
      redirect_to @engagement
    else
      render :new, status: :unprocessable_content
    end
  end

  def show
    @engagement = Engagement.find(params[:id])
  end

  # Request a graceful stop. The running background thread sees the `cancelling`
  # status at its next agent turn and halts, marking the engagement `cancelled`.
  def cancel
    engagement = Engagement.find(params[:id])
    engagement.update!(status: "cancelling") if engagement.running?
    redirect_to engagement
  end

  def report
    engagement = Engagement.find(params[:id])
    if engagement.report_pdf_path.present? && File.exist?(engagement.report_pdf_path)
      send_file engagement.report_pdf_path, type: "application/pdf", disposition: "attachment",
                filename: "fizzle-engagement-#{engagement.id}.pdf"
    else
      redirect_to engagement, alert: "Report is not ready yet."
    end
  end

  private

  def engagement_params
    params.require(:engagement).permit(:scan_id, :target, :objective)
  end
end
