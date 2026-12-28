FROM ruby:3.4.13
WORKDIR /rig
COPY Gemfile ./
RUN bundle install --quiet && mkdir -p /out && chmod 777 /out
COPY app.rb run.rb ./
