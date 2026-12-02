//+------------------------------------------------------------------+
//| AI_SMART_MONEY_GOLD_SCALPER_M5.mq5                               |
//| M5 trend-alignment scalper with smart-money confirmation         |
//| Adaptive outcome journal; no fixed take-profit                   |
//+------------------------------------------------------------------+
#property strict
#property version   "2.00"
#property description "Gold M5 smart-money scalper V2: structure confirmation, safer sizing, position-level learning and live status panel."

#include <Trade/Trade.mqh>
CTrade trade;

input group "GENERAL"
input string InpTradeSymbol       = "";       // Blank = chart symbol
input ENUM_TIMEFRAMES InpTF       = PERIOD_M5;
input ulong  InpMagic              = 26120101;
input double InpFixedLot           = 0.01;
input int    InpMaxSpreadPoints    = 80;
input int    InpDeviationPoints   = 20;
input bool   InpAllowBuy           = true;
input bool   InpAllowSell          = true;
input bool   InpOnePositionOnly    = true;

input group "DIRECTION INDICATORS"
input int    InpFastEMA            = 20;
input int    InpMidEMA             = 50;
input int    InpSlowEMA            = 200;
input int    InpADXPeriod          = 14;
input double InpMinADX             = 18.0;
input int    InpRSIPeriod          = 14;
input int    InpATRPeriod          = 14;
input int    InpMACDFast            = 12;
input int    InpMACDSlow            = 26;
input int    InpMACDSignal          = 9;

input group "SMART MONEY ENTRY"
input int    InpSwingLookback      = 12;
input int    InpTrendCandlesMin    = 3;
input int    InpTrendCandlesMax    = 5;
input int    InpMinEntryScore      = 7;
input double InpPullbackATR        = 0.35;
input bool   InpRequireVWAP        = true;
input bool   InpRequireLiquiditySweep = false;

input group "RISK AND SMART TRAIL"
input double InpInitialSL_ATR      = 1.6;
input double InpTrailStartATR      = 0.8;
input double InpTrailDistanceATR   = 1.15;
input double InpTrailLockATR       = 0.35;
input double InpTrailStepPoints    = 20;
input double InpMaxRiskPercent     = 1.0;     // Used only when InpUseRiskLot=true
input bool   InpUseRiskLot         = false;
input double InpMaxLot             = 0.05;

input group "ADAPTIVE LEARNING"
input bool   InpLearningEnabled    = true;
input int    InpLearningWindow     = 20;
input int    InpLearningMinSamples = 5;
input int    InpLearningScoreAdjust = 2;

input group "STRUCTURE AND DASHBOARD"
input bool   InpUseBreakOfStructure = true;
input int    InpBOSLookback         = 8;
input bool   InpShowDashboard       = true;

int hFast=INVALID_HANDLE, hMid=INVALID_HANDLE, hSlow=INVALID_HANDLE;
int hADX=INVALID_HANDLE, hRSI=INVALID_HANDLE, hATR=INVALID_HANDLE, hMACD=INVALID_HANDLE;
datetime lastBarTime=0;
string tradeSymbol;
string gvPrefix;
int wins=0, losses=0;
double recentResults[100];
int recentCount=0;
string dashboardStatus="Initializing";
string lastSetupReason="Waiting for a closed M5 candle";
int lastSetupScore=0;
int lastSetupDirection=0;

struct SignalData
{
   int direction;
   int score;
   string reason;
   double atr;
};

bool IsGoldSymbol()
{
   string s=tradeSymbol;
   StringToUpper(s);
   return (StringFind(s,"XAU")>=0 || StringFind(s,"GOLD")>=0);
}

double BufferValue(const int handle,const int buffer,const int shift)
{
   double v[];
   ArraySetAsSeries(v,true);
   if(CopyBuffer(handle,buffer,shift,1,v)!=1) return EMPTY_VALUE;
   return v[0];
}

bool GetRates(MqlRates &rates[],int count)
{
   ArraySetAsSeries(rates,true);
   return (CopyRates(tradeSymbol,InpTF,0,count,rates)==count);
}

double GetDailyVWAP()
{
   MqlRates r[];
   ArraySetAsSeries(r,true);
   int copied=CopyRates(tradeSymbol,InpTF,0,400,r);
   if(copied<5) return 0.0;
   MqlDateTime today;
   TimeToStruct(TimeCurrent(),today);
   double pv=0.0,vol=0.0;
   for(int i=0;i<copied;i++)
   {
      MqlDateTime bt;
      TimeToStruct(r[i].time,bt);
      if(bt.year!=today.year || bt.mon!=today.mon || bt.day!=today.day) continue;
      double typical=(r[i].high+r[i].low+r[i].close)/3.0;
      double v=(double)r[i].tick_volume;
      pv+=typical*v;
      vol+=v;
   }
   if(vol<=0.0) return 0.0;
   return pv/vol;
}

bool BullishEngulfing(const MqlRates &a,const MqlRates &b)
{
   return (a.close>a.open && b.close<b.open && a.close>b.open && a.open<b.close);
}
bool BearishEngulfing(const MqlRates &a,const MqlRates &b)
{
   return (a.close<a.open && b.close>b.open && a.close<b.open && a.open>b.close);
}
bool BullishRejection(const MqlRates &a)
{
   double body=MathAbs(a.close-a.open);
   double lower=MathMin(a.open,a.close)-a.low;
   double upper=a.high-MathMax(a.open,a.close);
   return (a.close>a.open && lower>body*1.4 && lower>upper);
}
bool BearishRejection(const MqlRates &a)
{
   double body=MathAbs(a.close-a.open);
   double upper=a.high-MathMax(a.open,a.close);
   double lower=MathMin(a.open,a.close)-a.low;
   return (a.close<a.open && upper>body*1.4 && upper>lower);
}

int DirectionalCandleCount(MqlRates &r[],int dir)
{
   int n=0;
   for(int i=1;i<=InpTrendCandlesMax;i++)
   {
      bool aligned=(dir>0 ? r[i].close>r[i].open : r[i].close<r[i].open);
      if(!aligned) break;
      n++;
   }
   return n;
}

bool BullishBOS(MqlRates &r[])
{
   double priorHigh=r[2].high;
   for(int i=3;i<=InpBOSLookback+1;i++) priorHigh=MathMax(priorHigh,r[i].high);
   return r[1].close>priorHigh;
}
bool BearishBOS(MqlRates &r[])
{
   double priorLow=r[2].low;
   for(int i=3;i<=InpBOSLookback+1;i++) priorLow=MathMin(priorLow,r[i].low);
   return r[1].close<priorLow;
}

bool BullishSweep(MqlRates &r[])
{
   double priorLow=r[2].low;
   for(int i=3;i<=InpSwingLookback+1;i++) priorLow=MathMin(priorLow,r[i].low);
   return (r[1].low<priorLow && r[1].close>priorLow);
}
bool BearishSweep(MqlRates &r[])
{
   double priorHigh=r[2].high;
   for(int i=3;i<=InpSwingLookback+1;i++) priorHigh=MathMax(priorHigh,r[i].high);
   return (r[1].high>priorHigh && r[1].close<priorHigh);
}

int AdaptiveMinimumScore()
{
   if(!InpLearningEnabled || recentCount<InpLearningMinSamples) return InpMinEntryScore;
   int n=MathMin(recentCount,InpLearningWindow);
   double total=0.0;
   for(int i=0;i<n;i++) total+=recentResults[i];
   double rate=total/(double)n;
   if(rate<0.40) return MathMin(12,InpMinEntryScore+InpLearningScoreAdjust);
   if(rate>0.65) return MathMax(5,InpMinEntryScore-1);
   return InpMinEntryScore;
}

SignalData BuildSignal()
{
   SignalData s; s.direction=0; s.score=0; s.reason="No alignment"; s.atr=0.0;
   lastSetupDirection=0; lastSetupScore=0; lastSetupReason="No complete alignment";
   MqlRates r[];
   int lookback=(InpSwingLookback>InpBOSLookback ? InpSwingLookback : InpBOSLookback);
   if(!GetRates(r,lookback+5)) return s;

   double fast=BufferValue(hFast,0,1), mid=BufferValue(hMid,0,1), slow=BufferValue(hSlow,0,1);
   double adx=BufferValue(hADX,0,1), plusDI=BufferValue(hADX,1,1), minusDI=BufferValue(hADX,2,1);
   double rsi=BufferValue(hRSI,0,1), atr=BufferValue(hATR,0,1);
   double macd=BufferValue(hMACD,0,1), macdSignal=BufferValue(hMACD,1,1);
   if(fast==EMPTY_VALUE || mid==EMPTY_VALUE || slow==EMPTY_VALUE || adx==EMPTY_VALUE ||
      rsi==EMPTY_VALUE || atr==EMPTY_VALUE || macd==EMPTY_VALUE || macdSignal==EMPTY_VALUE) return s;
   s.atr=atr;

   double vwap=GetDailyVWAP();
   bool up=(fast>mid && mid>slow && r[1].close>mid);
   bool down=(fast<mid && mid<slow && r[1].close<mid);
   if(!up && !down) return s;

   int dir=up?1:-1;
   int score=0;
   string why="";
   if((dir>0 && plusDI>minusDI && adx>=InpMinADX) ||
      (dir<0 && minusDI>plusDI && adx>=InpMinADX)) { score+=2; why+="ADX/DI "; }
   if((dir>0 && rsi>50.0) || (dir<0 && rsi<50.0)) { score++; why+="RSI "; }
   if((dir>0 && macd>macdSignal) || (dir<0 && macd<macdSignal)) { score++; why+="MACD "; }
   if(!InpRequireVWAP || vwap<=0.0 ||
      (dir>0 && r[1].close>vwap) || (dir<0 && r[1].close<vwap)) { score++; why+="VWAP "; }

   int candleCount=DirectionalCandleCount(r,dir);
   if(candleCount>=InpTrendCandlesMin) { score++; why+="3-5 candle flow "; }

   bool pattern=(dir>0 ? (BullishEngulfing(r[1],r[2]) || BullishRejection(r[1]))
                       : (BearishEngulfing(r[1],r[2]) || BearishRejection(r[1])));
   if(pattern) { score+=2; why+="candle pattern "; }

   bool sweep=(dir>0 ? BullishSweep(r) : BearishSweep(r));
   if(sweep) { score+=2; why+="liquidity sweep "; }
   if(InpRequireLiquiditySweep && !sweep) return s;

   bool bos=(dir>0 ? BullishBOS(r) : BearishBOS(r));
   if(InpUseBreakOfStructure && bos) { score+=2; why+="break of structure "; }

   double distance=MathAbs(r[1].close-fast);
   bool pullback=(distance<=atr*InpPullbackATR);
   if(pullback) { score++; why+="EMA pullback "; }

   // Require a confirmed directional close; avoid chasing a candle far from the fast EMA.
   if(dir>0 && r[1].close<=r[1].open) return s;
   if(dir<0 && r[1].close>=r[1].open) return s;

   s.direction=dir; s.score=score; s.reason=why;
   lastSetupDirection=dir; lastSetupScore=score; lastSetupReason=why;
   return s;
}

double NormalizeVolume(double volume)
{
   double minv=SymbolInfoDouble(tradeSymbol,SYMBOL_VOLUME_MIN);
   double maxv=MathMin(SymbolInfoDouble(tradeSymbol,SYMBOL_VOLUME_MAX),InpMaxLot);
   double step=SymbolInfoDouble(tradeSymbol,SYMBOL_VOLUME_STEP);
   if(step<=0.0) return 0.0;
   volume=MathMax(minv,MathMin(maxv,volume));
   volume=MathFloor(volume/step)*step;
   int digits=2;
   if(step<0.01) digits=3;
   return NormalizeDouble(volume,digits);
}

double CalculateLot(double slDistance)
{
   if(!InpUseRiskLot) return NormalizeVolume(InpFixedLot);
   double equity=AccountInfoDouble(ACCOUNT_EQUITY);
   double risk=equity*InpMaxRiskPercent/100.0;
   double tickValue=SymbolInfoDouble(tradeSymbol,SYMBOL_TRADE_TICK_VALUE);
   double tickSize=SymbolInfoDouble(tradeSymbol,SYMBOL_TRADE_TICK_SIZE);
   if(tickValue<=0.0 || tickSize<=0.0 || slDistance<=0.0) return NormalizeVolume(InpFixedLot);
   double lossPerLot=(slDistance/tickSize)*tickValue;
   if(lossPerLot<=0.0) return NormalizeVolume(InpFixedLot);
   return NormalizeVolume(risk/lossPerLot);
}

bool HasOurPosition()
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0 || !PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL)==tradeSymbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC)==InpMagic) return true;
   }
   return false;
}

void OpenSignal(const SignalData &s)
{
   if(s.direction==0 || s.score<AdaptiveMinimumScore()) return;
   if(InpOnePositionOnly && HasOurPosition()) return;
   if((s.direction>0 && !InpAllowBuy) || (s.direction<0 && !InpAllowSell)) return;

   MqlTick tick;
   if(!SymbolInfoTick(tradeSymbol,tick)) return;
   double point=SymbolInfoDouble(tradeSymbol,SYMBOL_POINT);
   if(point<=0.0 || (tick.ask-tick.bid)/point>InpMaxSpreadPoints) return;

   int digits=(int)SymbolInfoInteger(tradeSymbol,SYMBOL_DIGITS);
   long stopsLevel=SymbolInfoInteger(tradeSymbol,SYMBOL_TRADE_STOPS_LEVEL);
   double minStop=(double)stopsLevel*point;
   double slDist=MathMax(s.atr*InpInitialSL_ATR,minStop+2.0*point);
   // Size the position using the final broker-compliant stop distance.
   double lot=CalculateLot(slDist);
   if(lot<=0.0) return;
   double sl=(s.direction>0 ? tick.ask-slDist : tick.bid+slDist);
   sl=NormalizeDouble(sl,digits);

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpDeviationPoints);
   trade.SetTypeFillingBySymbol(tradeSymbol);
   bool ok=false;
   if(s.direction>0) ok=trade.Buy(lot,tradeSymbol,0.0,sl,0.0,"AI-SMART-MONEY BUY");
   else              ok=trade.Sell(lot,tradeSymbol,0.0,sl,0.0,"AI-SMART-MONEY SELL");
   if(!ok)
   {
      dashboardStatus="ENTRY REJECTED: "+trade.ResultRetcodeDescription();
      Print("Entry failed. Retcode=",trade.ResultRetcode()," ",trade.ResultRetcodeDescription());
   }
   else
   {
      dashboardStatus=(s.direction>0 ? "BUY OPENED" : "SELL OPENED");
      Print("Entry opened. Direction=",s.direction," Score=",s.score," Setup=",s.reason);
   }
}

void ManageSmartTrail()
{
   MqlTick tick;
   if(!SymbolInfoTick(tradeSymbol,tick)) return;
   double atr=BufferValue(hATR,0,0);
   if(atr==EMPTY_VALUE || atr<=0.0) return;
   double point=SymbolInfoDouble(tradeSymbol,SYMBOL_POINT);
   int digits=(int)SymbolInfoInteger(tradeSymbol,SYMBOL_DIGITS);
   long stopsLevel=SymbolInfoInteger(tradeSymbol,SYMBOL_TRADE_STOPS_LEVEL);
   double minStop=(double)stopsLevel*point+2.0*point;

   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0 || !PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL)!=tradeSymbol ||
         (ulong)PositionGetInteger(POSITION_MAGIC)!=InpMagic) continue;

      long type=PositionGetInteger(POSITION_TYPE);
      double open=PositionGetDouble(POSITION_PRICE_OPEN);
      double oldSL=PositionGetDouble(POSITION_SL);
      double oldTP=PositionGetDouble(POSITION_TP);
      double price=(type==POSITION_TYPE_BUY ? tick.bid : tick.ask);
      double profitDistance=(type==POSITION_TYPE_BUY ? price-open : open-price);
      if(profitDistance<atr*InpTrailStartATR) continue;

      double lockDistance=MathMax(atr*InpTrailLockATR,point*5.0);
      double trailDistance=MathMax(atr*InpTrailDistanceATR,minStop);
      double candidate;
      if(type==POSITION_TYPE_BUY)
      {
         candidate=MathMax(open+lockDistance,price-trailDistance);
         candidate=MathMin(candidate,tick.bid-minStop);
         candidate=NormalizeDouble(candidate,digits);
         if(oldSL==0.0 || candidate>oldSL+InpTrailStepPoints*point)
         {
            if(!trade.PositionModify(ticket,candidate,oldTP))
               Print("BUY trail modify failed. Retcode=",trade.ResultRetcode()," ",trade.ResultRetcodeDescription());
         }
      }
      else
      {
         candidate=MathMin(open-lockDistance,price+trailDistance);
         candidate=MathMax(candidate,tick.ask+minStop);
         candidate=NormalizeDouble(candidate,digits);
         if(oldSL==0.0 || candidate<oldSL-InpTrailStepPoints*point)
         {
            if(!trade.PositionModify(ticket,candidate,oldTP))
               Print("SELL trail modify failed. Retcode=",trade.ResultRetcode()," ",trade.ResultRetcodeDescription());
         }
      }
   }
}

void LoadLearning()
{
   wins=(int)GlobalVariableGet(gvPrefix+"W");
   losses=(int)GlobalVariableGet(gvPrefix+"L");
   recentCount=0;
   for(int i=0;i<100;i++)
   {
      string key=gvPrefix+"R"+IntegerToString(i);
      if(!GlobalVariableCheck(key)) break;
      recentResults[recentCount++]=GlobalVariableGet(key);
   }
}
void SaveLearning()
{
   GlobalVariableSet(gvPrefix+"W",wins);
   GlobalVariableSet(gvPrefix+"L",losses);
   for(int i=0;i<recentCount;i++)
      GlobalVariableSet(gvPrefix+"R"+IntegerToString(i),recentResults[i]);
}
void RecordOutcome(double net)
{
   if(net>0.0) wins++; else losses++;
   if(!InpLearningEnabled) return;
   int maxKeep=MathMin(100,MathMax(InpLearningWindow,InpLearningMinSamples));
   if(recentCount>=maxKeep)
   {
      for(int i=1;i<recentCount;i++) recentResults[i-1]=recentResults[i];
      recentCount--;
   }
   recentResults[recentCount++]=(net>0.0?1.0:0.0);
   SaveLearning();
   Print("Learning journal updated. W=",wins," L=",losses," Recent samples=",recentCount,
         " Next minimum score=",AdaptiveMinimumScore());
}

void UpdateDashboard()
{
   if(!InpShowDashboard) { Comment(""); return; }
   int total=wins+losses;
   double winRate=(total>0 ? 100.0*(double)wins/(double)total : 0.0);
   string direction=(lastSetupDirection>0 ? "BUY" : (lastSetupDirection<0 ? "SELL" : "WAIT"));
   string pos=(HasOurPosition() ? "POSITION ACTIVE" : "NO OPEN POSITION");
   Comment("AI SMART MONEY GOLD SCALPER  V2.00\n",
           "Symbol: ",tradeSymbol," | TF: ",EnumToString(InpTF),"\n",
           "Market read: ",direction," | Score: ",lastSetupScore," / ",AdaptiveMinimumScore(),"\n",
           "Setup: ",lastSetupReason,"\n",
           "Status: ",dashboardStatus," | ",pos,"\n",
           "Learning journal: W ",wins," / L ",losses," | Win rate ",DoubleToString(winRate,1),"%\n",
           "Trail: ATR ",DoubleToString(InpTrailStartATR,2)," start / ",DoubleToString(InpTrailDistanceATR,2)," distance | No fixed TP");
}

int OnInit()
{
   tradeSymbol=(InpTradeSymbol==""?_Symbol:InpTradeSymbol);
   if(!SymbolSelect(tradeSymbol,true)) return INIT_FAILED;
   if(!IsGoldSymbol()) Print("Warning: this EA is designed for XAUUSD/GOLD symbols.");
   hFast=iMA(tradeSymbol,InpTF,InpFastEMA,0,MODE_EMA,PRICE_CLOSE);
   hMid=iMA(tradeSymbol,InpTF,InpMidEMA,0,MODE_EMA,PRICE_CLOSE);
   hSlow=iMA(tradeSymbol,InpTF,InpSlowEMA,0,MODE_EMA,PRICE_CLOSE);
   hADX=iADX(tradeSymbol,InpTF,InpADXPeriod);
   hRSI=iRSI(tradeSymbol,InpTF,InpRSIPeriod,PRICE_CLOSE);
   hATR=iATR(tradeSymbol,InpTF,InpATRPeriod);
   hMACD=iMACD(tradeSymbol,InpTF,InpMACDFast,InpMACDSlow,InpMACDSignal,PRICE_CLOSE);
   if(hFast==INVALID_HANDLE || hMid==INVALID_HANDLE || hSlow==INVALID_HANDLE ||
      hADX==INVALID_HANDLE || hRSI==INVALID_HANDLE || hATR==INVALID_HANDLE || hMACD==INVALID_HANDLE)
      return INIT_FAILED;
   gvPrefix="AISMG_"+tradeSymbol+"_"+IntegerToString((int)InpMagic)+"_";
   LoadLearning();
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpDeviationPoints);
   trade.SetTypeFillingBySymbol(tradeSymbol);
   dashboardStatus="SCANNING";
   Print("AI SMART MONEY GOLD SCALPER V2 initialized on ",tradeSymbol);
   UpdateDashboard();
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   Comment("");
   if(hFast!=INVALID_HANDLE) IndicatorRelease(hFast);
   if(hMid!=INVALID_HANDLE) IndicatorRelease(hMid);
   if(hSlow!=INVALID_HANDLE) IndicatorRelease(hSlow);
   if(hADX!=INVALID_HANDLE) IndicatorRelease(hADX);
   if(hRSI!=INVALID_HANDLE) IndicatorRelease(hRSI);
   if(hATR!=INVALID_HANDLE) IndicatorRelease(hATR);
   if(hMACD!=INVALID_HANDLE) IndicatorRelease(hMACD);
}

void OnTick()
{
   ManageSmartTrail();
   UpdateDashboard();
   MqlRates r[];
   if(!GetRates(r,2)) { dashboardStatus="WAITING FOR PRICE DATA"; return; }
   if(r[0].time==lastBarTime) return;
   lastBarTime=r[0].time;
   SignalData signal=BuildSignal();
   if(signal.direction!=0)
   {
      dashboardStatus="VALIDATING "+(signal.direction>0 ? "BUY" : "SELL")+" SETUP";
      Print("Setup scan: direction=",signal.direction," score=",signal.score,
            "/",AdaptiveMinimumScore()," details=",signal.reason);
   }
   else dashboardStatus="WAITING: NO COMPLETE ALIGNMENT";
   OpenSignal(signal);
   UpdateDashboard();
}

void OnTradeTransaction(const MqlTradeTransaction &trans,
                         const MqlTradeRequest &request,
                         const MqlTradeResult &result)
{
   if(trans.type!=TRADE_TRANSACTION_DEAL_ADD || trans.deal==0) return;
   if(!HistoryDealSelect(trans.deal)) return;
   if(HistoryDealGetString(trans.deal,DEAL_SYMBOL)!=tradeSymbol) return;
   if((ulong)HistoryDealGetInteger(trans.deal,DEAL_MAGIC)!=InpMagic) return;
   long entry=HistoryDealGetInteger(trans.deal,DEAL_ENTRY);
   if(entry!=DEAL_ENTRY_OUT && entry!=DEAL_ENTRY_OUT_BY && entry!=DEAL_ENTRY_INOUT) return;
   ulong positionId=(ulong)HistoryDealGetInteger(trans.deal,DEAL_POSITION_ID);
   // Do not train on partial exits. Wait until the position is fully closed,
   // then score the combined net result once for the whole position.
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0 || !PositionSelectByTicket(ticket)) continue;
      if((ulong)PositionGetInteger(POSITION_IDENTIFIER)==positionId) return;
   }
   string processedKey=gvPrefix+"P"+IntegerToString((long)positionId);
   if(GlobalVariableCheck(processedKey)) return;
   if(!HistorySelectByPosition(positionId)) return;
   double net=0.0;
   for(int d=0;d<HistoryDealsTotal();d++)
   {
      ulong deal=HistoryDealGetTicket(d);
      if(deal==0) continue;
      net+=HistoryDealGetDouble(deal,DEAL_PROFIT)+
           HistoryDealGetDouble(deal,DEAL_SWAP)+
           HistoryDealGetDouble(deal,DEAL_COMMISSION);
   }
   GlobalVariableSet(processedKey,1.0);
   RecordOutcome(net);
   dashboardStatus=(net>=0.0 ? "LAST POSITION PROFIT" : "LAST POSITION LOSS");
}
//+------------------------------------------------------------------+
